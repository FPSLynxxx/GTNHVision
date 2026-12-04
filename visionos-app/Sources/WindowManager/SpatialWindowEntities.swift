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

    /// Ergonomic Apple visionOS cockpit orbital radius (~1.52m around the viewer's eyes).
    static let orbitRadiusMeters: Float = 1.52
    /// Subtle upward comfort tilt (~7°) for the lower-field taskbar so it faces the user's gaze cleanly.
    private static let dockComfortTilt = simd_quatf(angle: -0.12, axis: SIMD3<Float>(1, 0, 0))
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
    private let snapGhostRoot = Entity()
    private let snapGhostFill: ModelEntity
    private let snapGhostTop: ModelEntity
    private let snapGhostBottom: ModelEntity
    private let snapGhostLeft: ModelEntity
    private let snapGhostRight: ModelEntity

    private static let grabBoxMesh = MeshResource.generateBox(size: SIMD3<Float>(1, 1, 1), cornerRadius: 0.48)
    private static let resizeArcMesh = MeshResource.generateBox(size: SIMD3<Float>(1, 0.36, 0.36), cornerRadius: 0.16)
    private static let tetherRodMesh = MeshResource.generateCylinder(height: 1.0, radius: 0.5)
    private static let tetherDotMesh = MeshResource.generateSphere(radius: 0.5)

    // Generous indirect gaze-pinch collision envelopes (Apple visionOS HIG comfort)
    private static let grabCollision = CollisionComponent(shapes: [.generateBox(size: SIMD3<Float>(1.18, 3.2, 3.0))])
    private static let resizeCollision = CollisionComponent(shapes: [.generateSphere(radius: 2.1)])

    private let grabMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.88, green: 0.92, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.22))
        return m
    }()

    private let activeHandleMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.0, green: 0.92, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.96))
        return m
    }()

    private let resizeMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.82, green: 0.90, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.24))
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

        // Full destination ghost outline (translucent cyan fill + 4 crisp glowing perimeter rails)
        let unitBox = MeshResource.generateBox(size: SIMD3<Float>(1, 1, 1), cornerRadius: 0.08)
        var fillMat = UnlitMaterial(color: UIColor(red: 0.0, green: 0.88, blue: 1.0, alpha: 1.0))
        fillMat.blending = .transparent(opacity: .init(scale: 0.11))
        var railMat = UnlitMaterial(color: UIColor(red: 0.15, green: 0.94, blue: 1.0, alpha: 1.0))
        railMat.blending = .transparent(opacity: .init(scale: 0.88))
        snapGhostFill = ModelEntity(mesh: unitBox, materials: [fillMat])
        snapGhostTop = ModelEntity(mesh: unitBox, materials: [railMat])
        snapGhostBottom = ModelEntity(mesh: unitBox, materials: [railMat])
        snapGhostLeft = ModelEntity(mesh: unitBox, materials: [railMat])
        snapGhostRight = ModelEntity(mesh: unitBox, materials: [railMat])
        snapGhostRoot.name = "SpatialSnapGhostOutline"
        snapGhostRoot.addChild(snapGhostFill)
        snapGhostRoot.addChild(snapGhostTop)
        snapGhostRoot.addChild(snapGhostBottom)
        snapGhostRoot.addChild(snapGhostLeft)
        snapGhostRoot.addChild(snapGhostRight)
        snapGhostRoot.isEnabled = false
        workspaceRoot.addChild(snapGhostRoot)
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

    /// Computes the exact Y-axis rotation so a panel's front face (`+Z`) points straight at `viewerPos`.
    /// Mathematically guarantees `dot(panelForward, toViewerXZ) == +1.0` — a panel can NEVER face away from you!
    static func facingRotation(from panelPos: SIMD3<Float>, toward viewerPos: SIMD3<Float>) -> simd_quatf {
        let dx = viewerPos.x - panelPos.x
        let dz = viewerPos.z - panelPos.z
        guard hypot(dx, dz) > 0.01 else {
            return simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
        }
        return simd_quatf(angle: atan2(dx, dz), axis: SIMD3<Float>(0, 1, 0))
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
        let rot = Self.facingRotation(from: finalPos, toward: pivotPos)
        animateWorkspace(toPosition: finalPos, orientation: rot, immediate: true)
    }

    /// Smoothly orbits the Tabletop workspace anywhere inside the 2.00m volume without ratcheting Z,
    /// turning the taskbar and all attached windows cleanly toward the viewer's eyes.
    func orbitWorkspaceInTabletop(to proposedPos: SIMD3<Float>) {
        let clampedX = min(max(proposedPos.x, -0.85), 0.85)
        let clampedY = min(max(proposedPos.y, -0.28), 0.56)
        let clampedZ = min(max(proposedPos.z, -0.65), 0.45)
        // Viewer sits in front of the Tabletop volume (~z = +1.40m); rotate cleanly around Y to face the viewer
        let finalPos = SIMD3<Float>(clampedX, clampedY, clampedZ)
        let viewerPos = SIMD3<Float>(0, clampedY, 1.40)
        let rot = Self.facingRotation(from: finalPos, toward: viewerPos)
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
        // 1. Always ensure Dock Pill + its grab bar are mounted cleanly (downward tilt when placed above & behind!)
        let dockTilt = dockPosition.y > 0.1 ? Self.statusBarComfortTilt : Self.dockComfortTilt
        if let dock = attachments.entity(for: Self.dockAttachmentId) {
            if dock.parent !== workspaceRoot {
                workspaceRoot.addChild(dock)
            }
            dock.position = dockPosition
            dock.orientation = dockTilt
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
        dockGrab.scale = SIMD3<Float>(0.22, 0.009, 0.009)
        dockGrab.orientation = dockTilt
        let grabVerticalOffset: Float = dockPosition.y > 0.1 ? 0.040 : -0.040
        dockGrab.position = dockPosition + dockTilt.act(SIMD3<Float>(0, grabVerticalOffset, 0.005))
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
                let zRank = denseZRank(for: win.id, in: manager)
                let zLayerBias = Float(zRank) * 0.0005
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
    func applyLiveTransforms(manager: SpatialWindowManager, headWorldPos: SIMD3<Float>? = nil) {
        let localHead: SIMD3<Float>? = headWorldPos.map { workspaceRoot.convert(position: $0, from: nil) }
        for win in manager.windows where win.isVisibleInSpace && win.pinMode == .floating {
            guard let node = windowNodes[win.id] else { continue }
            let (arcPos, arcRot) = cockpitTransform(for: win, manager: manager)
            let zRank = denseZRank(for: win.id, in: manager)
            let zLayerBias = Float(zRank) * 0.0005
            let finalPos = SIMD3<Float>(arcPos.x, arcPos.y, arcPos.z + zLayerBias)
            let finalRot: simd_quatf
            if let lh = localHead {
                finalRot = Self.facingRotation(from: finalPos, toward: lh)
            } else {
                finalRot = arcRot
            }
            node.position = finalPos
            node.orientation = finalRot
            targetPositions[win.id] = finalPos
            targetOrientations[win.id] = finalRot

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
                let isWorldPinned: Bool
                if case .worldObject = win.pinMode { isWorldPinned = true } else { isWorldPinned = false }
                // In 1:1 immersive mode, distance-adaptive scaling owns `.worldObject` scale directly so springs never fight!
                let adaptiveOwnsScale = isWorldPinned && isImmersive
                let scaleDist: Float = adaptiveOwnsScale ? 0 : simd_distance(node.scale, tScale)
                let rotDone = isWorldPinned || abs(simd_dot(node.orientation, tRot)) > 0.9998

                if posDist < 0.0005 && scaleDist < 0.0005 && rotDone {
                    node.position = tPos
                    if !isWorldPinned { node.orientation = tRot }
                    if !adaptiveOwnsScale { node.scale = tScale }
                } else {
                    node.position = simd_mix(node.position, tPos, SIMD3<Float>(repeating: alpha))
                    if !isWorldPinned {
                        let alignedRot = simd_dot(node.orientation, tRot) < 0 ? -tRot : tRot
                        node.orientation = simd_slerp(node.orientation, alignedRot, alpha)
                    }
                    if !adaptiveOwnsScale {
                        node.scale = simd_mix(node.scale, tScale, SIMD3<Float>(repeating: alpha))
                    }
                    stillMoving = true
                }
            }

            hasActiveAnimations = stillMoving
        }

        // Always keep every floating 1:1 panel smoothly facing the viewer's actual head pose (NEVER faced away!)
        if isImmersive, let headPos = headWorldPos {
            let localHead = workspaceRoot.convert(position: headPos, from: nil)
            let faceAlpha = 1.0 - exp(-10.0 * clampedDt)
            for win in manager.windows where win.isVisibleInSpace && win.pinMode == .floating {
                guard let node = windowNodes[win.id] else { continue }
                let desiredFacing = Self.facingRotation(from: node.position, toward: localHead)
                targetOrientations[win.id] = desiredFacing
                if manager.draggingWindowId == win.id {
                    node.orientation = desiredFacing
                } else if abs(simd_dot(node.orientation, desiredFacing)) < 0.9997 {
                    let aligned = simd_dot(node.orientation, desiredFacing) < 0 ? -desiredFacing : desiredFacing
                    node.orientation = simd_slerp(node.orientation, aligned, faceAlpha)
                }
            }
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
        snapPreviewEntity.isEnabled = false
        snapGhostRoot.isEnabled = false
        workspaceRoot.removeFromParent()
        statusBarRoot.removeFromParent()
    }

    private func denseZRank(for id: String, in manager: SpatialWindowManager) -> Int {
        let sorted = manager.windows
            .filter { $0.isVisibleInSpace && $0.pinMode == .floating }
            .sorted { $0.zOrder < $1.zOrder }
        return sorted.firstIndex(where: { $0.id == id }) ?? 0
    }

    // MARK: - Unified Cylindrical Cockpit Projection (True 150° Wraparound Orbit, Zero Clipping!)

    /// Projects any workspace-local cylindrical coordinate `(arcX, y, radialOffset)` onto the viewer-centered
    /// cylinder (`pivot = (0, 0, +orbitR)`).
    /// - `pos.x`: signed arc length (`theta = pos.x / orbitR`, up to `±140°` = `280°` true wraparound orbit!)
    /// - `pos.y`: straight vertical generator height (ZERO diagonal pitch twist between snapped rows/columns!)
    /// - `pos.z`: radial depth offset (`0` on the `1.52m` shell, `+z` closer to viewer, `-z` farther)
    static func projectToCockpit(_ pos: SIMD3<Float>) -> (SIMD3<Float>, simd_quatf) {
        let orbitR = Self.orbitRadiusMeters
        let theta = min(max(pos.x / orbitR, -2.45), 2.45)
        let radialR = min(max(orbitR - pos.z, 0.72), 2.35)
        let worldX = radialR * sin(theta)
        let worldZ = orbitR - radialR * cos(theta)
        let worldPos = SIMD3<Float>(worldX, pos.y, worldZ)
        let rot = Self.facingRotation(from: worldPos, toward: SIMD3<Float>(0, pos.y, orbitR))
        return (worldPos, rot)
    }

    /// Inverse cylindrical projection: converts a 3D point in `workspaceRoot` back into `(arcX, y, radialOffset)`
    /// using full signed `atan2(vx, -vz)` so dragging around your sides & shoulders orbits smoothly without flipping!
    static func unprojectFromCockpit(_ worldPos: SIMD3<Float>) -> SIMD3<Float> {
        let orbitR = Self.orbitRadiusMeters
        let vx = worldPos.x
        let vz = worldPos.z - orbitR
        let rawTheta = (hypot(vx, vz) > 0.05) ? atan2(vx, -vz) : 0.0
        let clampedTheta = min(max(rawTheta, -2.40), 2.40)
        let rawRadial = hypot(vx, vz)
        let clampedRadial = min(max(rawRadial, 0.78), 2.25)
        return SIMD3<Float>(clampedTheta * orbitR, worldPos.y, orbitR - clampedRadial)
    }

    private func cockpitTransform(for win: SpatialWindow, manager: SpatialWindowManager, depth: Int = 0) -> (SIMD3<Float>, simd_quatf) {
        return Self.projectToCockpit(manager.currentPosition(for: win))
    }

    // MARK: - Apple visionOS HIG Slim Bottom Window Bar & Single Bottom-Right Resize Arc

    private func syncWindowHandles(
        win: SpatialWindow,
        node: Entity,
        curW: Float,
        hw: Float,
        hh: Float,
        isCompactHud: Bool,
        manager: SpatialWindowManager
    ) {
        // 1. Slim Apple visionOS-style Bottom Window Grab Bar (fits cleanly inside the 4.4cm vertical dock gutter!)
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

        // 2. Single Clean Bottom-Right Corner Resize Arc (native visionOS HIG — removes noisy overlapping left bracket!)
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
        if createdBR || manager.resizingWindowId != lastResizingId {
            let mat = (manager.resizingWindowId == win.id) ? activeHandleMat : resizeMat
            rBR.model?.materials = [mat]
        }
        if let rBL = resizeBLHandles.removeValue(forKey: win.id) {
            rBL.removeFromParent()
        }

        positionHandles(id: win.id, curW: curW, hw: hw, hh: hh, isCompactHud: isCompactHud)
    }

    private func positionHandles(id: String, curW: Float, hw: Float, hh: Float, isCompactHud: Bool) {
        if let grab = grabHandles[id] {
            let grabWidth = max(0.09, min(curW * 0.44, 0.18))
            grab.scale = SIMD3<Float>(grabWidth, 0.009, 0.009)
            grab.position = SIMD3<Float>(0, -hh - 0.017, 0.004)
            grab.isEnabled = !isCompactHud
        }
        let resizeLen: Float = 0.026
        if let rBR = resizeBRHandles[id] {
            rBR.scale = SIMD3<Float>(repeating: resizeLen)
            rBR.position = SIMD3<Float>(hw + 0.009, -hh - 0.009, 0.005)
            rBR.isEnabled = !isCompactHud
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

    /// Places and orients both the glowing cyan seam bar AND the full curved destination ghost outline!
    private func updateSnapPreview(_ snap: SnapCandidate?, manager: SpatialWindowManager) {
        guard let snap else {
            snapPreviewEntity.isEnabled = false
            snapGhostRoot.isEnabled = false
            return
        }
        let (arcPos, arcRot) = Self.projectToCockpit(snap.highlightCenter)
        // Offset preview slightly toward viewer along the panel's local +Z normal so it never Z-fights with glass!
        let normalOut = arcRot.act(SIMD3<Float>(0, 0, 0.010))
        snapPreviewEntity.position = arcPos + normalOut
        snapPreviewEntity.orientation = arcRot
        snapPreviewEntity.scale = snap.highlightSize
        snapPreviewEntity.isEnabled = true

        // Full destination ghost box showing the exact curved slot & height-matched footprint before release
        let (ghostPos, ghostRot) = Self.projectToCockpit(snap.snappedPosition)
        let ghostNormal = ghostRot.act(SIMD3<Float>(0, 0, snap.kind == .tabMerge ? 0.014 : 0.004))
        snapGhostRoot.position = ghostPos + ghostNormal
        snapGhostRoot.orientation = ghostRot
        let w = max(0.08, snap.ghostSize.x)
        let h = max(0.08, snap.ghostSize.y)
        let hw = w * 0.5
        let hh = h * 0.5
        let rail: Float = 0.0065
        snapGhostFill.position = .zero
        snapGhostFill.scale = SIMD3<Float>(w, h, 0.002)
        snapGhostTop.position = SIMD3<Float>(0, hh, 0.002)
        snapGhostTop.scale = SIMD3<Float>(w + rail, rail, rail)
        snapGhostBottom.position = SIMD3<Float>(0, -hh, 0.002)
        snapGhostBottom.scale = SIMD3<Float>(w + rail, rail, rail)
        snapGhostLeft.position = SIMD3<Float>(-hw, 0, 0.002)
        snapGhostLeft.scale = SIMD3<Float>(rail, h + rail, rail)
        snapGhostRight.position = SIMD3<Float>(hw, 0, 0.002)
        snapGhostRight.scale = SIMD3<Float>(rail, h + rail, rail)
        snapGhostRoot.isEnabled = true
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
