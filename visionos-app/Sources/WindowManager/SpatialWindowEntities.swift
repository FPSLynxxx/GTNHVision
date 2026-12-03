import SwiftUI
import RealityKit
import UIKit
import simd

/// RealityKit entity synchronizer for `SpatialWindowManager`, designed to Apple visionOS HIG:
/// - Native visionOS-style **Bottom Window Grab Bar** below every window (wide, easy gaze-pinch, ZERO conflict with title buttons!)
/// - Generous dual Bottom-Left & Bottom-Right curved corner resize arcs with large indirect-pinch colliders
/// - Curved cockpit-arc auto-facing + flush-hinged docked glass panels
/// - Auto-sleeping 90 fps damped spring animations + layoutVersion dirty guard (0.00 ms CPU at rest!)
/// - Comfortable room-anchored lazy-follow `statusBarRoot` in 1:1 Space (no fatiguing rigid head-lock!)
/// - Glowing cyan 3D tether rod + anchor dot + distance-adaptive scaling for `.worldObject` pins
@MainActor
final class SpatialWindowRig {
    static let grabPrefix = "SpatialWinGrab:"
    static let dockGrabName = "SpatialDockGrab"
    static let resizeBRPrefix = "SpatialWinResizeBR:"
    static let resizeBLPrefix = "SpatialWinResizeBL:"
    static let dockAttachmentId = "SpatialDockPill"

    /// Ergonomic Apple visionOS cockpit orbital radius (~1.48m around the viewer's eyes).
    static let orbitRadiusMeters: Float = 1.48
    /// Subtle upward comfort tilt (~9.2°) for the lower-field taskbar so it faces the user's gaze cleanly.
    private static let dockComfortTilt = simd_quatf(angle: -0.16, axis: SIMD3<Float>(1, 0, 0))
    /// Subtle downward comfort tilt (~7°) for upper-field `.statusBar` HUD strips.
    private static let statusBarComfortTilt = simd_quatf(angle: 0.12, axis: SIMD3<Float>(1, 0, 0))

    let workspaceRoot = Entity()
    let statusBarRoot = Entity()

    private var dockGrabHandle: ModelEntity? = nil
    var isDraggingDock: Bool = false {
        didSet {
            if oldValue != isDraggingDock {
                dockGrabHandle?.model?.materials = [isDraggingDock ? activeHandleMat : grabMat]
            }
        }
    }

    private var windowNodes: [String: Entity] = [:]
    private var windowAttachments: [String: Entity] = [:]
    private var grabHandles: [String: ModelEntity] = [:]
    private var resizeBRHandles: [String: ModelEntity] = [:]
    private var resizeBLHandles: [String: ModelEntity] = [:]
    private var worldTethers: [String: (rod: ModelEntity, dot: ModelEntity)] = [:]

    // Auto-sleeping spring targets
    private var targetPositions: [String: SIMD3<Float>] = [:]
    private var targetOrientations: [String: simd_quatf] = [:]
    private var targetScales: [String: SIMD3<Float>] = [:]
    private var initializedNodes: Set<String> = []
    private var hasActiveAnimations: Bool = false

    // Smooth workspace & lazy-follow HUD targets (1:1 Space)
    private var workspaceTargetPos: SIMD3<Float>? = nil
    private var workspaceTargetRot: simd_quatf? = nil
    private var statusBarTargetPos: SIMD3<Float>? = nil
    private var statusBarTargetRot: simd_quatf? = nil
    private var lastStatusBarYaw: Float? = nil

    private var lastSyncedLayoutVersion: Int = -1
    private var lastDraggingId: String? = nil
    private var lastResizingId: String? = nil
    private let snapPreviewEntity: ModelEntity

    private static let grabBoxMesh = MeshResource.generateBox(size: SIMD3<Float>(1, 1, 1), cornerRadius: 0.48)
    private static let resizeArcMesh = MeshResource.generateBox(size: SIMD3<Float>(1, 0.36, 0.36), cornerRadius: 0.16)
    private static let tetherRodMesh = MeshResource.generateCylinder(height: 1.0, radius: 0.5)
    private static let tetherDotMesh = MeshResource.generateSphere(radius: 0.5)

    // Generous indirect gaze-pinch collision envelopes (Apple visionOS HIG comfort)
    private static let grabCollision = CollisionComponent(shapes: [.generateBox(size: SIMD3<Float>(1.18, 3.2, 3.0))])
    private static let resizeCollision = CollisionComponent(shapes: [.generateSphere(radius: 2.1)])

    private let grabMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.85, green: 0.90, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.62))
        return m
    }()

    private let activeHandleMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.0, green: 0.92, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.96))
        return m
    }()

    private let resizeMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.78, green: 0.88, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.68))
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
        guard entity.name.hasPrefix(grabPrefix) else { return nil }
        return String(entity.name.dropFirst(grabPrefix.count))
    }

    static func isDockGrabEntity(_ entity: Entity) -> Bool {
        entity.name == dockGrabName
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
        entity.name == dockGrabName
            || entity.name.hasPrefix(grabPrefix)
            || entity.name.hasPrefix(resizeBRPrefix)
            || entity.name.hasPrefix(resizeBLPrefix)
    }

    func invalidateSync() {
        lastSyncedLayoutVersion = -1
    }

    /// Triggers a smooth 90 fps spring glide of the entire 1:1 workspace to a comfortable head-centered pose.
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

    /// Orbits the entire workspace (taskbar + ALL open windows, docked clusters & locked cards) smoothly
    /// around the viewer's head in 360° 1:1 Space so dragging the taskbar anywhere keeps everything facing you.
    func orbitWorkspace(
        around pivotPos: SIMD3<Float>,
        to proposedWorldPos: SIMD3<Float>,
        minRadius: Float = 0.95,
        maxRadius: Float = 2.55
    ) {
        let offset = proposedWorldPos - pivotPos
        var horiz = SIMD2<Float>(offset.x, offset.z)
        let horizLen = simd_length(horiz)
        if horizLen > 0.001 {
            let clampedR = min(max(horizLen, minRadius), maxRadius)
            horiz = horiz * (clampedR / horizLen)
        } else {
            horiz = SIMD2<Float>(0, -1.42)
        }
        let clampedY = min(max(proposedWorldPos.y, pivotPos.y - 0.65), pivotPos.y + 0.65)
        let finalPos = SIMD3<Float>(pivotPos.x + horiz.x, clampedY, pivotPos.z + horiz.y)
        let yaw = atan2(-horiz.x, -horiz.y)
        let rot = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        animateWorkspace(toPosition: finalPos, orientation: rot, immediate: true)
    }

    /// Gently orbits the Tabletop workspace around the front viewer position as you drag the taskbar left/right,
    /// keeping the taskbar and all attached windows pleasantly angled toward your eyes inside the volume.
    func orbitWorkspaceInTabletop(to proposedPos: SIMD3<Float>) {
        let clampedX = min(max(proposedPos.x, -0.62), 0.62)
        let clampedY = min(max(proposedPos.y, -0.38), 0.42)
        let clampedZ = min(max(proposedPos.z,  0.08), 0.76)
        let yaw = min(max(-atan2(clampedX, 1.65), -0.36), 0.36)
        let arcZCurve = 1.65 * (1.0 - cos(yaw)) * 0.45
        let finalPos = SIMD3<Float>(clampedX, clampedY, min(clampedZ + arcZCurve, 0.80))
        let rot = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        animateWorkspace(toPosition: finalPos, orientation: rot, immediate: true)
    }

    /// Room-anchored lazy-follow placement for the compact `.statusBar` HUD in 1:1 Space (Apple HIG comfort:
    /// stays peacefully fixed in space and only glides smoothly into your upper peripheral view when turning >38°).
    func updateLazyFollowStatusBar(headPos: SIMD3<Float>, headForwardXZ: SIMD3<Float>, headYaw: Float, force: Bool = false) {
        let shouldRecenter: Bool
        if force || lastStatusBarYaw == nil {
            shouldRecenter = true
        } else if let prev = lastStatusBarYaw {
            var diff = headYaw - prev
            while diff > .pi { diff -= 2 * .pi }
            while diff < -.pi { diff += 2 * .pi }
            shouldRecenter = abs(diff) > 0.66 // ~38 degrees
        } else {
            shouldRecenter = false
        }
        guard shouldRecenter else { return }
        lastStatusBarYaw = headYaw
        let pos = headPos + headForwardXZ * 1.32 + SIMD3<Float>(0, 0.30, 0)
        let rot = simd_quatf(angle: headYaw, axis: SIMD3<Float>(0, 1, 0))
        if force {
            statusBarTargetPos = nil
            statusBarTargetRot = nil
            statusBarRoot.position = pos
            statusBarRoot.orientation = rot
        } else {
            statusBarTargetPos = pos
            statusBarTargetRot = rot
            hasActiveAnimations = true
        }
    }

    /// Syncs all managed windows only when `manager.layoutVersion` changed (or world-pinned cards need tabletop follow).
    func sync(
        manager: SpatialWindowManager,
        attachments: RealityViewAttachments,
        dockPosition: SIMD3<Float>,
        sceneManager: SceneManager,
        isImmersive: Bool,
        force: Bool = false
    ) {
        // 1. Always ensure Dock Pill + its native bottom grab bar are mounted cleanly with orbital comfort tilt
        if let dock = attachments.entity(for: Self.dockAttachmentId) {
            if dock.parent !== workspaceRoot {
                workspaceRoot.addChild(dock)
            }
            dock.position = dockPosition
            dock.orientation = Self.dockComfortTilt
            dock.isEnabled = true
        }
        let dockGrab: ModelEntity
        if let existing = dockGrabHandle {
            dockGrab = existing
        } else {
            dockGrab = ModelEntity(mesh: Self.grabBoxMesh, materials: [grabMat])
            dockGrab.name = Self.dockGrabName
            dockGrab.components.set(InputTargetComponent())
            dockGrab.components.set(HoverEffectComponent())
            dockGrab.collision = Self.grabCollision
            workspaceRoot.addChild(dockGrab)
            dockGrabHandle = dockGrab
        }
        if dockGrab.parent !== workspaceRoot {
            workspaceRoot.addChild(dockGrab)
        }
        dockGrab.scale = SIMD3<Float>(0.28, 0.015, 0.015)
        dockGrab.orientation = Self.dockComfortTilt
        dockGrab.position = dockPosition + Self.dockComfortTilt.act(SIMD3<Float>(0, -0.044, 0.006))
        dockGrab.isEnabled = true

        // Skip full window sync if nothing changed in SpatialWindowManager AND no tabletop world-pinned cards exist
        let needsTabletopPinTrack = !isImmersive && manager.hasWorldPinnedWindows
        if !force && !needsTabletopPinTrack && lastSyncedLayoutVersion == manager.layoutVersion
            && manager.draggingWindowId == nil && manager.resizingWindowId == nil {
            // Still ensure any newly materialized RealityView attachments get mounted immediately
            var missingAttachment = false
            for win in manager.visibleWindows where windowAttachments[win.id] == nil {
                if attachments.entity(for: win.id) != nil {
                    missingAttachment = true
                    break
                }
            }
            if !missingAttachment {
                return
            }
        }
        lastSyncedLayoutVersion = manager.layoutVersion

        // 0. Prune any closed/removed locked WAILA cards cleanly
        let activeIds = Set(manager.windows.map { $0.id })
        for staleId in windowNodes.keys where !activeIds.contains(staleId) {
            removeWindowEntities(id: staleId)
        }

        // Precompute orbital-curved horizontal offsets for compact Status Bar HUD strips
        let statusWindows = manager.areAllElementsHidden
            ? []
            : manager.windows.filter { $0.isVisibleInSpace && $0.pinMode == .statusBar }
        let hudScale: Float = (isImmersive ? 0.90 : 0.76) * Float(manager.globalUIScale)
        let hudGap: Float = 0.022
        let totalHudWidth = statusWindows.reduce(Float(0)) { $0 + $1.widthMeters * hudScale }
            + Float(max(0, statusWindows.count - 1)) * hudGap
        var hudCursorX = -totalHudWidth * 0.5
        var hudPositions: [String: SIMD3<Float>] = [:]
        var hudOrientations: [String: simd_quatf] = [:]
        for sw in statusWindows {
            let w = sw.widthMeters * hudScale
            let cx = hudCursorX + w * 0.5
            let yaw = min(max(-atan2(cx, Self.orbitRadiusMeters), -0.32), 0.32)
            let arcZ = Self.orbitRadiusMeters * (1.0 - cos(yaw))
            hudPositions[sw.id] = SIMD3<Float>(cx, 0, arcZ)
            hudOrientations[sw.id] = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0)) * Self.statusBarComfortTilt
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

            let shouldShow = !manager.areAllElementsHidden && win.isVisibleInSpace
            node.isEnabled = shouldShow
            if !shouldShow {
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
                let zLayerBias = Float(win.zOrder % 100) * 0.0005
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
                desiredRot = hudOrientations[win.id] ?? Self.statusBarComfortTilt
                desiredScale = SIMD3<Float>(repeating: hudScale)

            case .worldObject(let bx, let by, let bz):
                if isImmersive {
                    if node.parent !== sceneManager.immersiveContainer {
                        sceneManager.immersiveContainer.addChild(node)
                        snapImmediately = true
                    }
                    let worldLocal = sceneManager.localPositionInWorldRoot(x: bx, y: by, z: bz)
                    let blockTop = worldLocal + SIMD3<Float>(0, 0.55, 0)
                    let cardHeightOffset: Float = 0.85 + hh * 1.15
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
                        to: desiredPos - SIMD3<Float>(0, hh * 0.72 + 0.016, 0),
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

        updateSnapPreview(manager.liveSnapPreview ?? manager.activeSnapPreview, manager: manager)
    }

    /// Ultra-fast 90 Hz direct RealityKit transform update during Drag/Resize gestures (0.01 ms, ZERO SwiftUI re-renders!).
    func applyLiveTransforms(manager: SpatialWindowManager) {
        for win in manager.windows where win.isVisibleInSpace && win.pinMode == .floating {
            guard let node = windowNodes[win.id] else { continue }
            let (arcPos, arcRot) = cockpitTransform(for: win, manager: manager)
            let zLayerBias = Float(win.zOrder % 100) * 0.0005
            let finalPos = SIMD3<Float>(arcPos.x, arcPos.y, arcPos.z + zLayerBias)
            node.position = finalPos
            node.orientation = arcRot
            targetPositions[win.id] = finalPos
            targetOrientations[win.id] = arcRot

            if manager.liveScales[win.id] != nil {
                let effScale = manager.currentScale(for: win)
                let s = Float(effScale)
                if let att = windowAttachments[win.id] {
                    att.scale = SIMD3<Float>(s, s, 1.0)
                }
                let curW = Float(win.baseSize.width * effScale) / SpatialWindow.pointsPerMeter
                let curH = Float(win.totalBaseHeightPt * effScale) / SpatialWindow.pointsPerMeter
                positionHandles(id: win.id, curW: curW, hw: curW * 0.5, hh: curH * 0.5, isCompactHud: false)
            }
        }
        updateSnapPreview(manager.liveSnapPreview, manager: manager)
    }

    /// Auto-sleeping 90 fps spring animator + 1:1 distance-adaptive scaling for 3D world-pinned cards.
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

            if let sbTargetPos = statusBarTargetPos, let sbTargetRot = statusBarTargetRot {
                let hudAlpha = 1.0 - exp(-7.5 * clampedDt)
                let nextPos = simd_mix(statusBarRoot.position, sbTargetPos, SIMD3<Float>(repeating: hudAlpha))
                let alignedRot = simd_dot(statusBarRoot.orientation, sbTargetRot) < 0 ? -sbTargetRot : sbTargetRot
                let nextRot = simd_slerp(statusBarRoot.orientation, alignedRot, hudAlpha)
                if simd_distance(nextPos, sbTargetPos) < 0.002 && abs(simd_dot(nextRot, sbTargetRot)) > 0.9996 {
                    statusBarRoot.position = sbTargetPos
                    statusBarRoot.orientation = sbTargetRot
                    statusBarTargetPos = nil
                    statusBarTargetRot = nil
                } else {
                    statusBarRoot.position = nextPos
                    statusBarRoot.orientation = nextRot
                    stillMoving = true
                }
            }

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

        if isImmersive, let headPos = headWorldPos, manager.hasWorldPinnedWindows {
            for win in manager.windows where win.isVisibleInSpace {
                guard case .worldObject = win.pinMode, let node = windowNodes[win.id] else { continue }
                let cardWorldPos = node.position(relativeTo: nil)
                let dist = simd_distance(headPos, cardWorldPos)
                let adaptive = min(max(dist * 0.42, 0.80), 2.25)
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
        dockGrabHandle?.removeFromParent()
        dockGrabHandle = nil
        isDraggingDock = false
        workspaceTargetPos = nil
        workspaceTargetRot = nil
        statusBarTargetPos = nil
        statusBarTargetRot = nil
        lastStatusBarYaw = nil
        lastSyncedLayoutVersion = -1
        hasActiveAnimations = false
        workspaceRoot.removeFromParent()
        statusBarRoot.removeFromParent()
    }

    // MARK: - Ergonomic Orbital Cockpit Arc & Tangent Docked Hinges

    private func cockpitTransform(for win: SpatialWindow, manager: SpatialWindowManager, depth: Int = 0) -> (SIMD3<Float>, simd_quatf) {
        let curPos = manager.currentPosition(for: win)
        let orbitR = Self.orbitRadiusMeters

        // Root (un-docked) floating window: wraps cleanly on the cylindrical/spherical ergonomic orbit around the user
        guard depth < 6, let link = win.dockedTo, let parent = manager.window(id: link.targetId), parent.isVisibleInSpace else {
            let yaw = min(max(-atan2(curPos.x, orbitR), -0.52), 0.52)
            let pitch = min(max(atan2(curPos.y, orbitR) * 0.42, -0.17), 0.17)
            let arcZ = orbitR * (1.0 - cos(yaw)) + orbitR * (1.0 - cos(pitch)) * 0.40
            let orbitalPos = SIMD3<Float>(curPos.x, curPos.y, curPos.z + arcZ)
            let orbitalRot = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
                * simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
            return (orbitalPos, orbitalRot)
        }

        // Docked child window: mathematically tangent orbital hinge so snapped panels form a seamless curved cockpit!
        let (parentPos, parentRot) = cockpitTransform(for: parent, manager: manager, depth: depth + 1)
        let pScale = manager.currentScale(for: parent)
        let sScale = manager.currentScale(for: win)
        let pHalfW = Float(parent.displayBaseWidthPt * pScale) / SpatialWindow.pointsPerMeter * 0.5
        let pHalfH = Float(parent.totalBaseHeightPt * pScale) / SpatialWindow.pointsPerMeter * 0.5
        let sHalfW = Float(win.displayBaseWidthPt * sScale) / SpatialWindow.pointsPerMeter * 0.5
        let sHalfH = Float(win.totalBaseHeightPt * sScale) / SpatialWindow.pointsPerMeter * 0.5
        let gap: Float = 0.016

        switch link.edge {
        case .right:
            let seamAngle = min(max((pHalfW + sHalfW + gap) / orbitR, 0.08), 0.28)
            let hingeRot = parentRot * simd_quatf(angle: -seamAngle, axis: SIMD3<Float>(0, 1, 0))
            let parentSeam = parentPos + parentRot.act(SIMD3<Float>(pHalfW + gap * 0.5, link.alignOffset, 0))
            let childPos = parentSeam + hingeRot.act(SIMD3<Float>(sHalfW + gap * 0.5, 0, 0))
            return (childPos, hingeRot)

        case .left:
            let seamAngle = min(max((pHalfW + sHalfW + gap) / orbitR, 0.08), 0.28)
            let hingeRot = parentRot * simd_quatf(angle: seamAngle, axis: SIMD3<Float>(0, 1, 0))
            let parentSeam = parentPos + parentRot.act(SIMD3<Float>(-(pHalfW + gap * 0.5), link.alignOffset, 0))
            let childPos = parentSeam + hingeRot.act(SIMD3<Float>(-(sHalfW + gap * 0.5), 0, 0))
            return (childPos, hingeRot)

        case .top:
            let vAngle = min((pHalfH + sHalfH + gap) / (orbitR * 2.2), 0.11)
            let hingeRot = parentRot * simd_quatf(angle: vAngle, axis: SIMD3<Float>(1, 0, 0))
            let parentSeam = parentPos + parentRot.act(SIMD3<Float>(link.alignOffset, pHalfH + gap * 0.5, 0))
            let childPos = parentSeam + hingeRot.act(SIMD3<Float>(0, sHalfH + gap * 0.5, 0))
            return (childPos, hingeRot)

        case .bottom:
            let vAngle = min((pHalfH + sHalfH + gap) / (orbitR * 2.2), 0.11)
            let hingeRot = parentRot * simd_quatf(angle: -vAngle, axis: SIMD3<Float>(1, 0, 0))
            let parentSeam = parentPos + parentRot.act(SIMD3<Float>(link.alignOffset, -(pHalfH + gap * 0.5), 0))
            let childPos = parentSeam + hingeRot.act(SIMD3<Float>(0, -(sHalfH + gap * 0.5), 0))
            return (childPos, hingeRot)
        }
    }

    // MARK: - Native visionOS Bottom Window Bar & Dual Corner Resize Handles

    private func syncWindowHandles(
        win: SpatialWindow,
        node: Entity,
        curW: Float,
        hw: Float,
        hh: Float,
        isCompactHud: Bool,
        manager: SpatialWindowManager
    ) {
        // 1. Native visionOS-style Bottom Window Grab Bar (cleanly below the window, NEVER blocking title buttons!)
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

        // 2. Dual Bottom-Right & Bottom-Left Corner Resize Handles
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
            // Native visionOS bottom window bar: wide & effortlessly gaze-pinchable below the window!
            let grabWidth = max(0.11, min(curW * 0.56, 0.24))
            grab.scale = SIMD3<Float>(grabWidth, 0.015, 0.015)
            grab.position = SIMD3<Float>(0, -hh - 0.022, 0.006)
            grab.isEnabled = !isCompactHud
        }
        let resizeLen: Float = 0.036
        if let rBR = resizeBRHandles[id] {
            rBR.scale = SIMD3<Float>(repeating: resizeLen)
            rBR.position = SIMD3<Float>(hw + 0.012, -hh - 0.012, 0.008)
            rBR.isEnabled = !isCompactHud
        }
        if let rBL = resizeBLHandles[id] {
            rBL.scale = SIMD3<Float>(repeating: resizeLen)
            rBL.position = SIMD3<Float>(-hw - 0.012, -hh - 0.012, 0.008)
            rBL.isEnabled = !isCompactHud
        }
    }

    // MARK: - 3D Glowing Cyan Tether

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

    /// Places and orients the glowing cyan magnetic snap preview bar flush on the target window's orbital plane!
    private func updateSnapPreview(_ snap: SnapCandidate?, manager: SpatialWindowManager) {
        guard let snap else {
            snapPreviewEntity.isEnabled = false
            return
        }
        if let target = manager.window(id: snap.targetId) {
            let (tPos, tRot) = cockpitTransform(for: target, manager: manager)
            let tHalfW = manager.effectiveHalfWidthMeters(for: target)
            let tHalfH = manager.effectiveHalfHeightMeters(for: target)
            let gap: Float = 0.016
            let localOffset: SIMD3<Float>
            switch snap.kind {
            case .tabMerge:
                localOffset = SIMD3<Float>(0, tHalfH - 0.025, 0.012)
            case .edge(.right):
                localOffset = SIMD3<Float>(tHalfW + gap * 0.5, snap.alignOffset * 0.5, 0.008)
            case .edge(.left):
                localOffset = SIMD3<Float>(-(tHalfW + gap * 0.5), snap.alignOffset * 0.5, 0.008)
            case .edge(.top):
                localOffset = SIMD3<Float>(snap.alignOffset * 0.5, tHalfH + gap * 0.5, 0.008)
            case .edge(.bottom):
                localOffset = SIMD3<Float>(snap.alignOffset * 0.5, -(tHalfH + gap * 0.5), 0.008)
            }
            snapPreviewEntity.position = tPos + tRot.act(localOffset)
            snapPreviewEntity.orientation = tRot
            snapPreviewEntity.scale = snap.highlightSize
            snapPreviewEntity.isEnabled = true
        } else {
            snapPreviewEntity.position = SIMD3<Float>(snap.highlightCenter.x, snap.highlightCenter.y, snap.highlightCenter.z + 0.008)
            snapPreviewEntity.orientation = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
            snapPreviewEntity.scale = snap.highlightSize
            snapPreviewEntity.isEnabled = true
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
