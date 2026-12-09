import SwiftUI
import RealityKit
import UIKit
import simd

/// Marker component for 3D entities that accept RealityKit 1-hand drag gestures
/// (world chunks, immersive cage, 3D window grab/resize/orbit handles, front pill grab).
/// Explicitly omitted from SwiftUI `ViewAttachmentEntity` so buttons like `X`, `-`, and `...`
/// inside 3D attachments never compete with RealityKit gesture recognizers.
struct Spatial3DDragTargetComponent: Component {}

/// Marker component for 3D world entities that accept tap-to-inspect, 2-hand rotate, and 2-hand magnify
/// (world chunks & immersive cage only — never 3D window handles or SwiftUI attachments).
struct Spatial3DWorldTargetComponent: Component {}

/// Clean RealityKit entity synchronizer for `WMStore` (Ground-Up Window Manager v2).
///
/// Responsibilities:
/// - Mounts ONLY spawned spatial windows (`WMStore.visibleWindows`), Status Bar capsules, and 3D World Pins.
///   (Main Settings & Control Panel live in the native XROS 2D `WindowGroup` — `WMControlHubView`.)
/// - Provides bottom grab bars (`WMGrab:`), bottom-right & bottom-left 3D resize handles (`WMResizeBR:` / `WMResizeBL:`),
///   and an optional workspace orbit handle (`WMOrbitGrab`) for alignment/placement.
/// - Renders magnetic snap seam + destination ghost preview (with visual cue when overlap-avoidance shifted the slot).
/// - Uses `layoutVersion` dirty guarding (0.00 ms at rest) + auto-sleeping damped springs + 90 Hz direct gesture updates.
@MainActor
final class WMRig {
    static let grabPrefix = "WMGrab:"
    static let resizeBRPrefix = "WMResizeBR:"
    static let resizeBLPrefix = "WMResizeBL:"
    static let orbitGrabName = "WMOrbitGrab"
    static let escapePillAttachmentId = "WMImmersiveEscapePill"

    private static var didRegisterGestureComponents = false

    static func registerSpatialGestureComponents() {
        guard !didRegisterGestureComponents else { return }
        didRegisterGestureComponents = true
        Spatial3DDragTargetComponent.registerComponent()
        Spatial3DWorldTargetComponent.registerComponent()
    }

    private static let statusBarTilt = simd_quatf(angle: 0.12, axis: SIMD3<Float>(1, 0, 0))

    let workspaceRoot = Entity()
    let statusBarRoot = Entity()

    private var windowNodes: [String: Entity] = [:]
    private var windowAttachments: [String: Entity] = [:]
    private var grabHandles: [String: ModelEntity] = [:]
    private var resizeBRHandles: [String: ModelEntity] = [:]
    private var resizeBLHandles: [String: ModelEntity] = [:]
    private var lastMasterStates: [String: Bool] = [:]
    private var orbitHandle: ModelEntity? = nil
    private var escapePillEntity: Entity? = nil
    private var escapePillBasePos: SIMD3<Float> = SIMD3<Float>(0, -0.48, 0.06)
    private var escapePillTargetOcclusion: Float = 1.0
    private var escapePillCurrentOcclusion: Float = 1.0

    var isOrbitingWorkspace: Bool = false {
        didSet {
            if oldValue != isOrbitingWorkspace {
                orbitHandle?.model?.materials = [isOrbitingWorkspace ? activeMat : grabMat]
            }
        }
    }

    // Auto-sleeping spring targets (nominal un-pulled positions/scales)
    private var targetPositions: [String: SIMD3<Float>] = [:]
    private var targetOrientations: [String: simd_quatf] = [:]
    private var targetScales: [String: SIMD3<Float>] = [:]
    private var baseNodePositions: [String: SIMD3<Float>] = [:]
    private var baseNodeScales: [String: SIMD3<Float>] = [:]
    private var initializedNodes: Set<String> = []
    private var hasActiveAnimations: Bool = false

    // Real-time anti-occlusion depth-clearance state (1:1 Space: pulls windows smoothly in front of walls/machines
    // while preserving exact apparent angular size — ZERO Early-Z penalty on the 3D Minecraft world!)
    private var occlusionCheckAccum: Float = 0.08
    private var lastOcclusionHeadPos: SIMD3<Float> = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
    private var lastOcclusionWorldOffset: SIMD3<Float> = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
    private var lastOcclusionWorldYaw: Float = Float.greatestFiniteMagnitude
    private var lastOcclusionWorldScale: Float = Float.greatestFiniteMagnitude
    private var lastOcclusionLayoutVersion: Int = -1
    private var needsOcclusionSettleRecheck: Bool = false
    private var targetOcclusionFactor: [String: Float] = [:]
    private var currentOcclusionFactor: [String: Float] = [:]

    // Post-pass sort group ONLY for 3D UI chrome handles/tethers/snap previews (never touches world Early-Z)
    private let uiChromeSortGroup = ModelSortGroup(depthPass: .postPass)

    private var workspaceTargetPos: SIMD3<Float>? = nil
    private var workspaceTargetRot: simd_quatf? = nil
    private var statusBarTargetPos: SIMD3<Float>? = nil
    private var statusBarTargetRot: simd_quatf? = nil
    private var lastStatusBarYaw: Float? = nil
    private var lastSyncedVersion: Int = -1
    private var lastDraggingId: String? = nil
    private var lastResizingId: String? = nil

    // Option A Floating Holographic Tabletop Stage host (reparents `sceneManager.dioramaContainer` into `windowNodes["tabletop"]`)
    private let tabletopStageHost = Entity()
    private let tabletopOffsetCompensator = Entity()

    // Magnetic snap seam + destination ghost wireframe
    private let snapSeamEntity: ModelEntity
    private let snapGhostRoot = Entity()
    private let snapGhostFill: ModelEntity
    private let snapGhostTop: ModelEntity
    private let snapGhostBottom: ModelEntity
    private let snapGhostLeft: ModelEntity
    private let snapGhostRight: ModelEntity

    private static let grabMesh = MeshResource.generateBox(size: SIMD3<Float>(1, 1, 1), cornerRadius: 0.48)
    private static let resizeMesh = MeshResource.generateBox(size: SIMD3<Float>(1, 0.36, 0.36), cornerRadius: 0.16)
    private static let grabCollision = CollisionComponent(
        shapes: [.generateBox(size: SIMD3<Float>(1.18, 2.6, 2.2))],
        filter: CollisionFilter(group: [.default, SceneManager.uiCollisionGroup], mask: .all)
    )
    // Compact 1.8 cm radius (3.6 cm diameter) resize handle collider — keeps bottom-corner buttons 100% unblocked!
    private static let resizeCollision = CollisionComponent(
        shapes: [.generateSphere(radius: 0.72)],
        filter: CollisionFilter(group: [.default, SceneManager.uiCollisionGroup], mask: .all)
    )

    private let grabMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.88, green: 0.92, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.24))
        return m
    }()

    private let resizeMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.82, green: 0.90, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.26))
        return m
    }()

    private let activeMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.0, green: 0.92, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.96))
        return m
    }()

    private let adjustedSnapMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 1.0, green: 0.78, blue: 0.20, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.94))
        return m
    }()

    /// Warm gold Master bottom grab bar material — ONLY assigned when >= 1 visible floating card is snapped to this root!
    private let masterGrabMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 1.0, green: 0.82, blue: 0.24, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.68))
        return m
    }()

    init() {
        Self.registerSpatialGestureComponents()
        workspaceRoot.name = "WMWorkspaceRoot"
        statusBarRoot.name = "WMStatusBarRoot"

        let unitBox = MeshResource.generateBox(size: SIMD3<Float>(1, 1, 1), cornerRadius: 0.08)
        snapSeamEntity = ModelEntity(mesh: unitBox, materials: [activeMat])
        snapSeamEntity.name = "WMSnapSeam"
        snapSeamEntity.components.set(ModelSortGroupComponent(group: uiChromeSortGroup, order: 250))
        snapSeamEntity.isEnabled = false
        workspaceRoot.addChild(snapSeamEntity)

        var fillMat = UnlitMaterial(color: UIColor(red: 0.0, green: 0.88, blue: 1.0, alpha: 1.0))
        fillMat.blending = .transparent(opacity: .init(scale: 0.11))
        snapGhostFill = ModelEntity(mesh: unitBox, materials: [fillMat])
        snapGhostTop = ModelEntity(mesh: unitBox, materials: [activeMat])
        snapGhostBottom = ModelEntity(mesh: unitBox, materials: [activeMat])
        snapGhostLeft = ModelEntity(mesh: unitBox, materials: [activeMat])
        snapGhostRight = ModelEntity(mesh: unitBox, materials: [activeMat])
        snapGhostFill.components.set(ModelSortGroupComponent(group: uiChromeSortGroup, order: 240))
        for edge in [snapGhostTop, snapGhostBottom, snapGhostLeft, snapGhostRight] {
            edge.components.set(ModelSortGroupComponent(group: uiChromeSortGroup, order: 245))
        }
        snapGhostRoot.name = "WMSnapGhost"
        snapGhostRoot.addChild(snapGhostFill)
        snapGhostRoot.addChild(snapGhostTop)
        snapGhostRoot.addChild(snapGhostBottom)
        snapGhostRoot.addChild(snapGhostLeft)
        snapGhostRoot.addChild(snapGhostRight)
        snapGhostRoot.isEnabled = false
        workspaceRoot.addChild(snapGhostRoot)
    }

    // MARK: - Entity Hit-Test Helpers

    static func grabWindowId(from entity: Entity) -> String? {
        guard entity.name.hasPrefix(grabPrefix) else { return nil }
        return String(entity.name.dropFirst(grabPrefix.count))
    }

    static func resizeTarget(from entity: Entity) -> (id: String, corner: WMResizeCorner)? {
        if entity.name.hasPrefix(resizeBRPrefix) {
            return (String(entity.name.dropFirst(resizeBRPrefix.count)), .bottomRight)
        }
        if entity.name.hasPrefix(resizeBLPrefix) {
            return (String(entity.name.dropFirst(resizeBLPrefix.count)), .bottomLeft)
        }
        return nil
    }

    static func isOrbitHandle(_ entity: Entity) -> Bool {
        entity.name == orbitGrabName
    }

    static func isChromeEntity(_ entity: Entity) -> Bool {
        var cur: Entity? = entity
        while let e = cur {
            let n = e.name
            // If we hit the 3D Minecraft terrain containers first, this is world geometry (NOT UI chrome!)
            if n == "DioramaContainer" || n == "GTNHWorldRoot" || n == "WMTabletopStageHost" || n == "WMTabletopOffsetCompensator" {
                return false
            }
            if n == orbitGrabName
                || n.hasPrefix(grabPrefix)
                || n.hasPrefix(resizeBRPrefix)
                || n.hasPrefix(resizeBLPrefix)
                || n.hasPrefix("WMNode:")
                || n == "WMWorkspaceRoot"
                || n == "WMStatusBarRoot"
                || n == escapePillAttachmentId
                || n == "TabletopFrontPillRoot"
                || n == "TabletopFrontPillGrab"
                || e is ViewAttachmentEntity {
                return true
            }
            cur = e.parent
        }
        return false
    }

    // MARK: - Workspace Orbit Placement / Alignment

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

    func orbitWorkspace(around pivot: SIMD3<Float>, to proposedWorldPos: SIMD3<Float>) {
        let pose = WMLayoutEngine.orbitWorkspacePose(around: pivot, proposedWorldPos: proposedWorldPos)
        animateWorkspace(toPosition: pose.position, orientation: pose.orientation, immediate: true)
    }

    func orbitWorkspaceInTabletop(to proposedPos: SIMD3<Float>) {
        let pose = WMLayoutEngine.tabletopWorkspacePose(proposedPos: proposedPos)
        animateWorkspace(toPosition: pose.position, orientation: pose.orientation, immediate: true)
    }

    /// Room-anchored lazy-follow placement for compact `.statusBar` capsules in 1:1 Space (turns gently past 38°).
    func updateLazyFollowStatusBar(headPos: SIMD3<Float>, headForwardXZ: SIMD3<Float>, headYaw: Float, force: Bool = false) {
        let shouldRecenter: Bool
        if force || lastStatusBarYaw == nil {
            shouldRecenter = true
        } else if let prev = lastStatusBarYaw {
            var diff = headYaw - prev
            while diff > .pi { diff -= 2 * .pi }
            while diff < -.pi { diff += 2 * .pi }
            shouldRecenter = abs(diff) > 0.66
        } else {
            shouldRecenter = false
        }
        guard shouldRecenter else { return }
        lastStatusBarYaw = headYaw
        let pos = headPos + headForwardXZ * 1.38 + SIMD3<Float>(0, 0.30, 0)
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

    // MARK: - Synchronize Windows, Status Bar & 3D World Pins

    func sync(
        store: WMStore,
        attachments: RealityViewAttachments,
        sceneManager: SceneManager,
        isImmersive: Bool,
        orbitHandlePosition: SIMD3<Float> = SIMD3<Float>(0, -0.34, 0.08),
        force: Bool = false
    ) {
        syncOrbitHandle(at: orbitHandlePosition, hasVisibleWindows: !store.visibleWindows.isEmpty)

        // Mount optional 1:1 Space Safety Escape Hatch pill below workspace when present.
        // Never attach `.postPass` ModelSortGroup to a ViewAttachmentEntity: visual depth must match
        // real hit-test depth; instead we pull it forward via anti-occlusion raycast in `stepAnimations`!
        if let escapeAtt = attachments.entity(for: Self.escapePillAttachmentId) {
            if escapeAtt.parent !== workspaceRoot {
                workspaceRoot.addChild(escapeAtt)
            }
            let basePos = orbitHandlePosition + SIMD3<Float>(0, -0.075, 0.04)
            escapePillBasePos = basePos
            if escapePillEntity !== escapeAtt {
                escapePillEntity = escapeAtt
                escapePillCurrentOcclusion = 1.0
                escapePillTargetOcclusion = 1.0
                escapeAtt.position = basePos
                escapeAtt.scale = SIMD3<Float>(repeating: 1.12)
            }
            escapeAtt.orientation = simd_quatf(angle: -0.14, axis: SIMD3<Float>(1, 0, 0))
            escapeAtt.isEnabled = isImmersive
        }

        let tabletopShouldRender = !isImmersive && !store.areAllHidden && store.windows.contains(where: { $0.kind == .tabletop && $0.isVisibleInSpace && $0.presentation == .floating })
        let tabletopDetached = tabletopShouldRender && (sceneManager.dioramaContainer.parent !== tabletopOffsetCompensator || !sceneManager.dioramaContainer.isEnabled)
        let handleStateChanged = (store.draggingWindowId != lastDraggingId) || (store.resizingWindowId != lastResizingId)
        if !force && !tabletopDetached && !handleStateChanged && lastSyncedVersion == store.layoutVersion
            && store.draggingWindowId == nil && store.resizingWindowId == nil {
            let missingAttachment = store.visibleWindows.contains {
                windowAttachments[$0.id] == nil && attachments.entity(for: $0.id) != nil
            }
            if !missingAttachment { return }
        }
        if handleStateChanged && store.draggingWindowId == nil && store.resizingWindowId == nil {
            lastOcclusionLayoutVersion = -1
        }
        lastSyncedVersion = store.layoutVersion

        // Prune removed pop-out instances
        let activeIds = Set(store.windows.map(\.id))
        for staleId in windowNodes.keys where !activeIds.contains(staleId) {
            removeWindowEntities(id: staleId)
        }

        // Precompute curved Status Bar arc positions
        let statusWindows = store.areAllHidden
            ? []
            : store.windows.filter { $0.isVisibleInSpace && $0.presentation == .statusBar && !(isImmersive && $0.kind == .tabletop) }
        let hudScale: Float = (isImmersive ? 0.90 : 0.78) * Float(store.globalUIScale)
        let hudGap: Float = 0.022
        let totalHudWidth = statusWindows.reduce(Float(0)) { $0 + $1.widthMeters() * hudScale }
            + Float(max(0, statusWindows.count - 1)) * hudGap
        var hudCursorX = -totalHudWidth * 0.5
        var hudPositions: [String: SIMD3<Float>] = [:]
        var hudOrientations: [String: simd_quatf] = [:]
        for sw in statusWindows {
            let w = sw.widthMeters() * hudScale
            let cx = hudCursorX + w * 0.5
            let yaw = min(max(-atan2(cx, WMLayoutEngine.orbitRadiusMeters), -0.32), 0.32)
            let arcZ = WMLayoutEngine.orbitRadiusMeters * (1.0 - cos(yaw))
            hudPositions[sw.id] = SIMD3<Float>(cx, 0, arcZ)
            hudOrientations[sw.id] = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0)) * Self.statusBarTilt
            hudCursorX += w + hudGap
        }

        for win in store.windows {
            let node: Entity
            if let existing = windowNodes[win.id] {
                node = existing
            } else {
                node = Entity()
                node.name = "WMNode:\(win.id)"
                workspaceRoot.addChild(node)
                windowNodes[win.id] = node
            }

            let shouldShow = !store.areAllHidden && win.isVisibleInSpace && !(isImmersive && win.kind == .tabletop)
            node.isEnabled = shouldShow
            if !shouldShow {
                if win.kind == .tabletop && !isImmersive {
                    tabletopStageHost.isEnabled = false
                }
                if let att = attachments.entity(for: win.id) ?? windowAttachments[win.id] {
                    att.isEnabled = false
                    att.removeFromParent()
                }
                windowAttachments.removeValue(forKey: win.id)
                initializedNodes.remove(win.id)
                continue
            }

            let effScale = store.effectiveScale(for: win)
            let scaleXY = store.liveScaleXY[win.id] ?? SIMD2<Float>(1.0, 1.0)
            let curW = (Float(win.displayBaseWidthPt * effScale) / WMWindow.pointsPerMeter) * scaleXY.x
            let curH = (Float(win.totalBaseHeightPt * effScale) / WMWindow.pointsPerMeter) * scaleXY.y
            let hw = curW * 0.5
            let hh = curH * 0.5
            let isStatusBar = (win.presentation == .statusBar)

            if let att = attachments.entity(for: win.id) {
                if att.parent !== node { node.addChild(att) }
                let s = Float(effScale)
                if win.kind == .tabletop && !isStatusBar {
                    att.position = SIMD3<Float>(0, -hh, 0.22 * s)
                    att.scale = SIMD3<Float>(s, s, 1.0)
                } else {
                    att.position = .zero
                    att.scale = SIMD3<Float>(s * scaleXY.x, s * scaleXY.y, 1.0)
                }
                att.isEnabled = true
                windowAttachments[win.id] = att
            }

            // Option A: Mount live stereoscopic 3D `sceneManager.dioramaContainer` directly inside the Tabletop WMWindow node!
            if win.kind == .tabletop && !isImmersive {
                let showHologram = (win.presentation == .floating)
                tabletopStageHost.name = "WMTabletopStageHost"
                tabletopOffsetCompensator.name = "WMTabletopOffsetCompensator"
                if tabletopStageHost.parent !== node {
                    node.addChild(tabletopStageHost)
                }
                if tabletopOffsetCompensator.parent !== tabletopStageHost {
                    tabletopStageHost.addChild(tabletopOffsetCompensator)
                }
                tabletopOffsetCompensator.position = -SceneManager.defaultTabletopWorldOffset
                if sceneManager.dioramaContainer.parent !== tabletopOffsetCompensator {
                    tabletopOffsetCompensator.addChild(sceneManager.dioramaContainer)
                }
                let stageScale = Float(effScale)
                tabletopStageHost.position = SIMD3<Float>(0, 0.04 * stageScale, -0.02 * stageScale)
                tabletopStageHost.scale = SIMD3<Float>(repeating: stageScale)
                tabletopStageHost.isEnabled = showHologram
                sceneManager.dioramaContainer.isEnabled = showHologram
            }

            var desiredPos: SIMD3<Float> = .zero
            var desiredRot = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
            var desiredScale = SIMD3<Float>(repeating: 1.0)
            var snapNow = !initializedNodes.contains(win.id)
                || store.draggingWindowId == win.id
                || store.resizingWindowId == win.id
                || store.livePositions[win.id] != nil
                || store.liveScales[win.id] != nil
                || store.liveScaleXY[win.id] != nil

            switch win.presentation {
            case .floating:
                if node.parent !== workspaceRoot {
                    workspaceRoot.addChild(node)
                    snapNow = true
                }
                node.components.remove(BillboardComponent.self)
                let pose = WMLayoutEngine.projectToOrbit(store.currentPosition(for: win))
                let zBias = Float(denseZRank(for: win.id, in: store)) * 0.0005
                desiredPos = SIMD3<Float>(pose.position.x, pose.position.y, pose.position.z + zBias)
                desiredRot = pose.orientation

            case .statusBar:
                if node.parent !== statusBarRoot {
                    statusBarRoot.addChild(node)
                    snapNow = true
                }
                node.components.remove(BillboardComponent.self)
                desiredPos = hudPositions[win.id] ?? .zero
                desiredRot = hudOrientations[win.id] ?? Self.statusBarTilt
                desiredScale = SIMD3<Float>(repeating: hudScale)
            }

            targetPositions[win.id] = desiredPos
            targetOrientations[win.id] = desiredRot
            targetScales[win.id] = desiredScale

            if snapNow {
                node.position = desiredPos
                node.orientation = desiredRot
                node.scale = desiredScale
                baseNodePositions[win.id] = desiredPos
                baseNodeScales[win.id] = desiredScale
                currentOcclusionFactor[win.id] = 1.0
                targetOcclusionFactor[win.id] = 1.0
                initializedNodes.insert(win.id)
            } else {
                let curBasePos = baseNodePositions[win.id] ?? node.position
                let curBaseScale = baseNodeScales[win.id] ?? node.scale
                if simd_distance(curBasePos, desiredPos) > 0.0005
                    || simd_distance(curBaseScale, desiredScale) > 0.0005
                    || abs(simd_dot(node.orientation, desiredRot)) < 0.9999 {
                    hasActiveAnimations = true
                }
            }

            syncHandles(for: win, node: node, curW: curW, hw: hw, hh: hh, isStatusBar: isStatusBar, store: store)
        }

        lastDraggingId = store.draggingWindowId
        lastResizingId = store.resizingWindowId
        updateSnapPreview(store.liveSnapPreview ?? store.activeSnapPreview)
    }

    /// 90 Hz direct RealityKit transform update during active 3D drag or independent W×H corner resize (zero SwiftUI re-renders).
    func applyLiveTransforms(store: WMStore) {
        for win in store.windows where win.isVisibleInSpace && win.presentation == .floating {
            // Keep Master bottom grab bar highlight strictly synced with active snapped children (including mid-drag breakaway!)
            let isMasterNow = store.isDockMaster(id: win.id)
            if lastMasterStates[win.id] != isMasterNow, let grab = grabHandles[win.id] {
                lastMasterStates[win.id] = isMasterNow
                grab.model?.materials = [store.draggingWindowId == win.id ? activeMat : (isMasterNow ? masterGrabMat : grabMat)]
            }

            guard store.livePositions[win.id] != nil
                || store.liveScales[win.id] != nil
                || store.liveScaleXY[win.id] != nil else { continue }
            guard let node = windowNodes[win.id] else { continue }
            let pose = WMLayoutEngine.projectToOrbit(store.currentPosition(for: win))
            let zBias = Float(denseZRank(for: win.id, in: store)) * 0.0005
            let finalPos = SIMD3<Float>(pose.position.x, pose.position.y, pose.position.z + zBias)
            let baseScale = targetScales[win.id] ?? SIMD3<Float>(repeating: 1.0)
            node.position = finalPos
            node.orientation = pose.orientation
            node.scale = baseScale
            targetPositions[win.id] = finalPos
            targetOrientations[win.id] = pose.orientation
            baseNodePositions[win.id] = finalPos
            baseNodeScales[win.id] = baseScale
            currentOcclusionFactor[win.id] = 1.0
            targetOcclusionFactor[win.id] = 1.0

            if store.liveScales[win.id] != nil || store.liveScaleXY[win.id] != nil {
                let effScale = store.effectiveScale(for: win)
                let s = Float(effScale)
                let scaleXY = store.liveScaleXY[win.id] ?? SIMD2<Float>(1.0, 1.0)
                let curW = (Float(win.displayBaseWidthPt * effScale) / WMWindow.pointsPerMeter) * scaleXY.x
                let curH = (Float(win.totalBaseHeightPt * effScale) / WMWindow.pointsPerMeter) * scaleXY.y
                if win.kind == .tabletop {
                    let curHH = curH * 0.5
                    windowAttachments[win.id]?.scale = SIMD3<Float>(s, s, 1.0)
                    windowAttachments[win.id]?.position = SIMD3<Float>(0, -curHH, 0.22 * s)
                    tabletopStageHost.position = SIMD3<Float>(0, 0.04 * s, -0.02 * s)
                    tabletopStageHost.scale = SIMD3<Float>(repeating: s)
                } else {
                    windowAttachments[win.id]?.scale = SIMD3<Float>(s * scaleXY.x, s * scaleXY.y, 1.0)
                }
                positionHandles(id: win.id, curW: curW, hw: curW * 0.5, hh: curH * 0.5, scale: s, isTabletop: win.kind == .tabletop, enabled: true)
            }
        }
        updateSnapPreview(store.liveSnapPreview)
    }

    func stepAnimations(
        dt: Float,
        store: WMStore,
        isImmersive: Bool,
        headWorldPos: SIMD3<Float>?,
        worldOffset: SIMD3<Float> = .zero,
        sceneManager: SceneManager? = nil,
        reduceMotion: Bool = false
    ) {
        let clampedDt = min(max(dt, 0.001), 0.05)
        // Apple visionOS HIG Accessibility: honor Reduce Motion by snapping layout transitions without spatial sliding.
        let alpha: Float = reduceMotion ? 1.0 : (1.0 - exp(-14.0 * clampedDt))

        if hasActiveAnimations {
            needsOcclusionSettleRecheck = true
            var stillMoving = false

            if let wsPos = workspaceTargetPos, let wsRot = workspaceTargetRot {
                let nextPos = simd_mix(workspaceRoot.position, wsPos, SIMD3<Float>(repeating: alpha))
                let alignedRot = simd_dot(workspaceRoot.orientation, wsRot) < 0 ? -wsRot : wsRot
                let nextRot = simd_slerp(workspaceRoot.orientation, alignedRot, alpha)
                if simd_distance(nextPos, wsPos) < 0.001 && abs(simd_dot(nextRot, wsRot)) > 0.9998 {
                    workspaceRoot.position = wsPos
                    workspaceRoot.orientation = wsRot
                    workspaceTargetPos = nil
                    workspaceTargetRot = nil
                } else {
                    workspaceRoot.position = nextPos
                    workspaceRoot.orientation = nextRot
                    stillMoving = true
                }
            }

            if let sbPos = statusBarTargetPos, let sbRot = statusBarTargetRot {
                let hudAlpha: Float = reduceMotion ? 1.0 : (1.0 - exp(-7.5 * clampedDt))
                let nextPos = simd_mix(statusBarRoot.position, sbPos, SIMD3<Float>(repeating: hudAlpha))
                let aligned = simd_dot(statusBarRoot.orientation, sbRot) < 0 ? -sbRot : sbRot
                let nextRot = simd_slerp(statusBarRoot.orientation, aligned, hudAlpha)
                if simd_distance(nextPos, sbPos) < 0.002 && abs(simd_dot(nextRot, sbRot)) > 0.9996 {
                    statusBarRoot.position = sbPos
                    statusBarRoot.orientation = sbRot
                    statusBarTargetPos = nil
                    statusBarTargetRot = nil
                } else {
                    statusBarRoot.position = nextPos
                    statusBarRoot.orientation = nextRot
                    stillMoving = true
                }
            }

            for win in store.windows where win.isVisibleInSpace {
                if store.draggingWindowId == win.id
                    || store.resizingWindowId == win.id
                    || store.livePositions[win.id] != nil
                    || store.liveScales[win.id] != nil
                    || store.liveScaleXY[win.id] != nil {
                    continue
                }
                guard let node = windowNodes[win.id],
                      let tPos = targetPositions[win.id],
                      let tRot = targetOrientations[win.id],
                      let tScale = targetScales[win.id] else { continue }

                var curBasePos = baseNodePositions[win.id] ?? node.position
                var curBaseScale = baseNodeScales[win.id] ?? node.scale

                let posDist = simd_distance(curBasePos, tPos)
                let scaleDist = simd_distance(curBaseScale, tScale)
                let rotDone = abs(simd_dot(node.orientation, tRot)) > 0.9998

                if posDist < 0.0005 && scaleDist < 0.0005 && rotDone {
                    curBasePos = tPos
                    node.orientation = tRot
                    curBaseScale = tScale
                } else {
                    curBasePos = simd_mix(curBasePos, tPos, SIMD3<Float>(repeating: alpha))
                    let aligned = simd_dot(node.orientation, tRot) < 0 ? -tRot : tRot
                    node.orientation = simd_slerp(node.orientation, aligned, alpha)
                    curBaseScale = simd_mix(curBaseScale, tScale, SIMD3<Float>(repeating: alpha))
                    stillMoving = true
                }
                baseNodePositions[win.id] = curBasePos
                baseNodeScales[win.id] = curBaseScale
                if !isImmersive || headWorldPos == nil {
                    node.position = curBasePos
                    node.scale = curBaseScale
                }
            }
            hasActiveAnimations = stillMoving
        }

        if isImmersive, !store.areAllHidden, let headPos = headWorldPos {
            // Anti-Occlusion Always-On-Top Depth Clearance (~20 Hz raycast, 90 Hz damped pull):
            // Detects any Minecraft wall/block/machine between your eyes and a spatial window and glides the window
            // forward along the eye ray with matching perspective scale so it is NEVER occluded and NEVER changes apparent size!
            occlusionCheckAccum += clampedDt
            let curWorldYaw = sceneManager?.immersiveYawRadians ?? 0
            let curWorldScale = sceneManager?.mixedSpaceScale ?? 1.0
            let headMoved = simd_distance(headPos, lastOcclusionHeadPos) > 0.015
            let worldMoved = simd_distance(worldOffset, lastOcclusionWorldOffset) > 0.05
            let worldRotated = abs(curWorldYaw - lastOcclusionWorldYaw) > 0.015
            let worldScaled = abs(curWorldScale - lastOcclusionWorldScale) > 0.005
            let layoutChanged = store.layoutVersion != lastOcclusionLayoutVersion
            if occlusionCheckAccum >= 0.08,
               (headMoved || worldMoved || worldRotated || worldScaled || layoutChanged || needsOcclusionSettleRecheck),
               let scene = workspaceRoot.scene {
                occlusionCheckAccum = 0
                lastOcclusionHeadPos = headPos
                lastOcclusionWorldOffset = worldOffset
                lastOcclusionWorldYaw = curWorldYaw
                lastOcclusionWorldScale = curWorldScale
                lastOcclusionLayoutVersion = store.layoutVersion
                if !hasActiveAnimations {
                    needsOcclusionSettleRecheck = false
                }
                for win in store.windows where win.isVisibleInSpace && win.kind != .tabletop {
                    if store.draggingWindowId == win.id
                        || store.resizingWindowId == win.id
                        || store.livePositions[win.id] != nil
                        || store.liveScales[win.id] != nil
                        || store.liveScaleXY[win.id] != nil {
                        targetOcclusionFactor[win.id] = 1.0
                        continue
                    }
                    guard let node = windowNodes[win.id], let parent = node.parent else { continue }
                    let basePos = baseNodePositions[win.id] ?? targetPositions[win.id] ?? node.position
                    let nominalWorld = parent.convert(position: basePos, to: nil)
                    let toWin = nominalWorld - headPos
                    let fullDist = simd_length(toWin)
                    guard fullDist > 0.36 else {
                        targetOcclusionFactor[win.id] = 1.0
                        continue
                    }

                    // Probe center + left/right flanks + top-left/top-right title bar (`...`, `-`, `X`)
                    // so terrain/machines poking into the top-right close cluster immediately pull the card forward!
                    let rawRight = node.convert(direction: SIMD3<Float>(1, 0, 0), to: nil)
                    let rightWorld = simd_length(rawRight) > 0.001 ? simd_normalize(rawRight) : SIMD3<Float>(1, 0, 0)
                    let rawUp = node.convert(direction: SIMD3<Float>(0, 1, 0), to: nil)
                    let upWorld = simd_length(rawUp) > 0.001 ? simd_normalize(rawUp) : SIMD3<Float>(0, 1, 0)
                    let effScale = store.effectiveScale(for: win)
                    let effW = Float(win.displayBaseWidthPt * effScale) / WMWindow.pointsPerMeter
                    let effH = Float(win.totalBaseHeightPt * effScale) / WMWindow.pointsPerMeter
                    let probeOffset = min(0.20, effW * 0.38)
                    let topOffset = max(0.04, effH * 0.42)
                    let targets: [SIMD3<Float>] = [
                        nominalWorld,
                        nominalWorld + rightWorld * probeOffset,
                        nominalWorld - rightWorld * probeOffset,
                        nominalWorld + upWorld * topOffset + rightWorld * probeOffset,
                        nominalWorld + upWorld * topOffset - rightWorld * probeOffset
                    ]

                    var minBlockingDist = fullDist
                    for pt in targets {
                        if let hit = scene.raycast(
                            from: headPos,
                            to: pt,
                            query: .nearest,
                            mask: SceneManager.worldCollisionGroup,
                            relativeTo: nil
                        ).first {
                            if hit.distance > 0.04 && hit.distance < minBlockingDist {
                                minBlockingDist = hit.distance
                            }
                        }
                    }

                    if minBlockingDist < fullDist - 0.04 {
                        let safeDist = max(0.34, minBlockingDist - 0.08)
                        targetOcclusionFactor[win.id] = min(max(safeDist / fullDist, 0.20), 1.0)
                    } else {
                        targetOcclusionFactor[win.id] = 1.0
                    }
                }

                // Also anti-occlude the 1:1 Safety Escape Pill (`Open Control Hub` / `Exit to Tabletop`)
                // so nearby Minecraft blocks never steal eye-gaze pinches in front of the pill!
                if let pill = escapePillEntity, pill.isEnabled, let parent = pill.parent {
                    let nominalWorld = parent.convert(position: escapePillBasePos, to: nil)
                    let fullDist = simd_length(nominalWorld - headPos)
                    if fullDist > 0.36 {
                        let rawRight = pill.convert(direction: SIMD3<Float>(1, 0, 0), to: nil)
                        let rightWorld = simd_length(rawRight) > 0.001 ? simd_normalize(rawRight) : SIMD3<Float>(1, 0, 0)
                        let pillTargets: [SIMD3<Float>] = [
                            nominalWorld,
                            nominalWorld + rightWorld * 0.14,
                            nominalWorld - rightWorld * 0.14
                        ]
                        var minBlocking = fullDist
                        for pt in pillTargets {
                            if let hit = scene.raycast(
                                from: headPos,
                                to: pt,
                                query: .nearest,
                                mask: SceneManager.worldCollisionGroup,
                                relativeTo: nil
                            ).first {
                                if hit.distance > 0.04 && hit.distance < minBlocking {
                                    minBlocking = hit.distance
                                }
                            }
                        }
                        if minBlocking < fullDist - 0.04 {
                            let safeDist = max(0.34, minBlocking - 0.08)
                            escapePillTargetOcclusion = min(max(safeDist / fullDist, 0.20), 1.0)
                        } else {
                            escapePillTargetOcclusion = 1.0
                        }
                    } else {
                        escapePillTargetOcclusion = 1.0
                    }
                }
            }

            let occAlpha: Float = reduceMotion ? 1.0 : (1.0 - exp(-16.0 * clampedDt))
            for win in store.windows where win.isVisibleInSpace && win.kind != .tabletop {
                if store.draggingWindowId == win.id
                    || store.resizingWindowId == win.id
                    || store.livePositions[win.id] != nil
                    || store.liveScales[win.id] != nil {
                    continue
                }
                guard let node = windowNodes[win.id], let parent = node.parent else { continue }
                let tgtF = targetOcclusionFactor[win.id] ?? 1.0
                let prevF = currentOcclusionFactor[win.id] ?? 1.0
                let basePos = baseNodePositions[win.id] ?? targetPositions[win.id] ?? node.position
                let baseScale = baseNodeScales[win.id] ?? targetScales[win.id] ?? SIMD3<Float>(repeating: 1.0)
                if prevF >= 0.999 && tgtF >= 0.999
                    && simd_distance(node.position, basePos) < 0.0004
                    && simd_distance(node.scale, baseScale) < 0.0004 {
                    continue
                }
                let curF = abs(tgtF - prevF) < 0.002 ? tgtF : (prevF + (tgtF - prevF) * occAlpha)
                currentOcclusionFactor[win.id] = curF

                if curF < 0.999 {
                    let nominalWorld = parent.convert(position: basePos, to: nil)
                    let pulledWorld = headPos + (nominalWorld - headPos) * curF
                    node.position = parent.convert(position: pulledWorld, from: nil)
                    node.scale = baseScale * curF
                } else {
                    node.position = basePos
                    node.scale = baseScale
                }
            }

            if let pill = escapePillEntity, pill.isEnabled, let parent = pill.parent {
                let tgtF = escapePillTargetOcclusion
                let prevF = escapePillCurrentOcclusion
                let basePillScale = SIMD3<Float>(repeating: 1.12)
                if !(prevF >= 0.999 && tgtF >= 0.999
                     && simd_distance(pill.position, escapePillBasePos) < 0.0004
                     && simd_distance(pill.scale, basePillScale) < 0.0004) {
                    let curF = abs(tgtF - prevF) < 0.002 ? tgtF : (prevF + (tgtF - prevF) * occAlpha)
                    escapePillCurrentOcclusion = curF
                    if curF < 0.999 {
                        let nominalWorld = parent.convert(position: escapePillBasePos, to: nil)
                        let pulledWorld = headPos + (nominalWorld - headPos) * curF
                        pill.position = parent.convert(position: pulledWorld, from: nil)
                        pill.scale = basePillScale * curF
                    } else {
                        pill.position = escapePillBasePos
                        pill.scale = basePillScale
                    }
                }
            }
        }
    }

    func teardown() {
        for id in Array(windowNodes.keys) { removeWindowEntities(id: id) }
        targetPositions.removeAll()
        targetOrientations.removeAll()
        targetScales.removeAll()
        baseNodePositions.removeAll()
        baseNodeScales.removeAll()
        targetOcclusionFactor.removeAll()
        currentOcclusionFactor.removeAll()
        lastMasterStates.removeAll()
        initializedNodes.removeAll()
        orbitHandle?.removeFromParent()
        orbitHandle = nil
        escapePillEntity = nil
        escapePillCurrentOcclusion = 1.0
        escapePillTargetOcclusion = 1.0
        tabletopOffsetCompensator.removeFromParent()
        tabletopStageHost.removeFromParent()
        snapSeamEntity.isEnabled = false
        snapGhostRoot.isEnabled = false
        workspaceRoot.removeFromParent()
        statusBarRoot.removeFromParent()
        workspaceTargetPos = nil
        workspaceTargetRot = nil
        statusBarTargetPos = nil
        statusBarTargetRot = nil
        lastStatusBarYaw = nil
        lastDraggingId = nil
        lastResizingId = nil
        isOrbitingWorkspace = false
        occlusionCheckAccum = 0.08
        lastOcclusionHeadPos = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
        lastOcclusionWorldOffset = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
        lastOcclusionWorldYaw = Float.greatestFiniteMagnitude
        lastOcclusionWorldScale = Float.greatestFiniteMagnitude
        lastOcclusionLayoutVersion = -1
        needsOcclusionSettleRecheck = false
        lastSyncedVersion = -1
        hasActiveAnimations = false
    }

    // MARK: - Private Handle, Tether & Snap Helpers

    private func syncOrbitHandle(at pos: SIMD3<Float>, hasVisibleWindows: Bool) {
        let handle: ModelEntity
        if let existing = orbitHandle {
            handle = existing
        } else {
            handle = ModelEntity(mesh: Self.grabMesh, materials: [grabMat])
            handle.name = Self.orbitGrabName
            handle.components.set(InputTargetComponent())
            handle.components.set(Spatial3DDragTargetComponent())
            handle.components.set(HoverEffectComponent())
            var a11y = AccessibilityComponent()
            a11y.isAccessibilityElement = true
            a11y.label = "Orbit Workspace"
            a11y.traits = .button
            handle.components.set(a11y)
            handle.components.set(ModelSortGroupComponent(group: uiChromeSortGroup, order: 210))
            handle.collision = Self.grabCollision
            workspaceRoot.addChild(handle)
            orbitHandle = handle
        }
        handle.scale = SIMD3<Float>(0.24, 0.010, 0.010)
        handle.position = pos
        handle.isEnabled = hasVisibleWindows
    }

    private func syncHandles(for win: WMWindow, node: Entity, curW: Float, hw: Float, hh: Float, isStatusBar: Bool, store: WMStore) {
        let grab: ModelEntity
        if let existing = grabHandles[win.id] {
            grab = existing
        } else {
            grab = ModelEntity(mesh: Self.grabMesh, materials: [grabMat])
            grab.name = Self.grabPrefix + win.id
            grab.components.set(InputTargetComponent())
            grab.components.set(Spatial3DDragTargetComponent())
            grab.components.set(HoverEffectComponent())
            var a11y = AccessibilityComponent()
            a11y.isAccessibilityElement = true
            a11y.label = "Move \(win.displayTitle)"
            a11y.traits = .button
            grab.components.set(a11y)
            grab.components.set(ModelSortGroupComponent(group: uiChromeSortGroup, order: 220))
            grab.collision = Self.grabCollision
            node.addChild(grab)
            grabHandles[win.id] = grab
        }
        let isMasterNow = store.isDockMaster(id: win.id)
        if store.draggingWindowId != lastDraggingId || lastMasterStates[win.id] != isMasterNow {
            lastMasterStates[win.id] = isMasterNow
            grab.model?.materials = [store.draggingWindowId == win.id ? activeMat : (isMasterNow ? masterGrabMat : grabMat)]
        }

        let rBR: ModelEntity
        if let existing = resizeBRHandles[win.id] {
            rBR = existing
        } else {
            rBR = ModelEntity(mesh: Self.resizeMesh, materials: [resizeMat])
            rBR.name = Self.resizeBRPrefix + win.id
            rBR.orientation = simd_quatf(angle: .pi * 0.25, axis: SIMD3<Float>(0, 0, 1))
            rBR.components.set(InputTargetComponent())
            rBR.components.set(Spatial3DDragTargetComponent())
            rBR.components.set(HoverEffectComponent())
            var a11yBR = AccessibilityComponent()
            a11yBR.isAccessibilityElement = true
            a11yBR.label = "Resize \(win.displayTitle) Bottom Right"
            a11yBR.traits = .button
            rBR.components.set(a11yBR)
            rBR.components.set(ModelSortGroupComponent(group: uiChromeSortGroup, order: 225))
            rBR.collision = Self.resizeCollision
            node.addChild(rBR)
            resizeBRHandles[win.id] = rBR
        }

        let rBL: ModelEntity
        if let existing = resizeBLHandles[win.id] {
            rBL = existing
        } else {
            rBL = ModelEntity(mesh: Self.resizeMesh, materials: [resizeMat])
            rBL.name = Self.resizeBLPrefix + win.id
            rBL.orientation = simd_quatf(angle: -.pi * 0.25, axis: SIMD3<Float>(0, 0, 1))
            rBL.components.set(InputTargetComponent())
            rBL.components.set(Spatial3DDragTargetComponent())
            rBL.components.set(HoverEffectComponent())
            var a11yBL = AccessibilityComponent()
            a11yBL.isAccessibilityElement = true
            a11yBL.label = "Resize \(win.displayTitle) Bottom Left"
            a11yBL.traits = .button
            rBL.components.set(a11yBL)
            rBL.components.set(ModelSortGroupComponent(group: uiChromeSortGroup, order: 225))
            rBL.collision = Self.resizeCollision
            node.addChild(rBL)
            resizeBLHandles[win.id] = rBL
        }

        if store.resizingWindowId != lastResizingId {
            let mat = (store.resizingWindowId == win.id) ? activeMat : resizeMat
            rBR.model?.materials = [mat]
            rBL.model?.materials = [mat]
        }

        // Position-locked windows (#7) hide grab/resize handles so they can never be accidentally moved or resized.
        let allowHandles = !isStatusBar && win.presentation == .floating && !win.isPositionLocked
        positionHandles(id: win.id, curW: curW, hw: hw, hh: hh, scale: Float(store.effectiveScale(for: win)), isTabletop: win.kind == .tabletop, enabled: allowHandles)
    }

    private func positionHandles(id: String, curW: Float, hw: Float, hh: Float, scale s: Float, isTabletop: Bool, enabled: Bool) {
        if let grab = grabHandles[id] {
            let w = max(0.09, min(curW * 0.44, 0.19))
            grab.scale = SIMD3<Float>(w, 0.009, 0.009)
            if isTabletop {
                grab.position = SIMD3<Float>(0, -hh - max(0.036, 0.036 * s), 0.224 * s)
            } else {
                grab.position = SIMD3<Float>(0, -hh - 0.022, 0.004)
            }
            grab.isEnabled = enabled
        }
        let len: Float = 0.025
        if let rBR = resizeBRHandles[id] {
            rBR.scale = SIMD3<Float>(repeating: len)
            if isTabletop {
                rBR.position = SIMD3<Float>(max(hw + 0.022, 0.156 * s), -hh - max(0.026, 0.026 * s), 0.225 * s)
            } else {
                rBR.position = SIMD3<Float>(hw + 0.022, -hh - 0.022, 0.004)
            }
            rBR.isEnabled = enabled
        }
        if let rBL = resizeBLHandles[id] {
            rBL.scale = SIMD3<Float>(repeating: len)
            if isTabletop {
                rBL.position = SIMD3<Float>(-max(hw + 0.022, 0.156 * s), -hh - max(0.026, 0.026 * s), 0.225 * s)
            } else {
                rBL.position = SIMD3<Float>(-hw - 0.022, -hh - 0.022, 0.004)
            }
            rBL.isEnabled = enabled
        }
    }

    private func updateSnapPreview(_ snap: WMSnapCandidate?) {
        guard let snap else {
            snapSeamEntity.isEnabled = false
            snapGhostRoot.isEnabled = false
            return
        }
        let railMat = snap.adjustedForOverlap ? adjustedSnapMat : activeMat
        snapSeamEntity.model?.materials = [railMat]
        snapGhostTop.model?.materials = [railMat]
        snapGhostBottom.model?.materials = [railMat]
        snapGhostLeft.model?.materials = [railMat]
        snapGhostRight.model?.materials = [railMat]

        let seamPose = WMLayoutEngine.projectToOrbit(snap.seamCenter)
        snapSeamEntity.position = seamPose.position + seamPose.orientation.act(SIMD3<Float>(0, 0, 0.010))
        snapSeamEntity.orientation = seamPose.orientation
        snapSeamEntity.scale = snap.seamSize
        snapSeamEntity.isEnabled = true

        let ghostPose = WMLayoutEngine.projectToOrbit(snap.snappedPosition)
        snapGhostRoot.position = ghostPose.position + ghostPose.orientation.act(SIMD3<Float>(0, 0, 0.004))
        snapGhostRoot.orientation = ghostPose.orientation
        let w = max(0.08, snap.ghostSize.x)
        let h = max(0.08, snap.ghostSize.y)
        let hw = w * 0.5
        let hh = h * 0.5
        let rail: Float = 0.0065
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

    private func denseZRank(for id: String, in store: WMStore) -> Int {
        let sorted = store.windows
            .filter { $0.isVisibleInSpace && $0.presentation == .floating }
            .sorted { $0.zOrder < $1.zOrder }
        return sorted.firstIndex { $0.id == id } ?? 0
    }

    private func removeWindowEntities(id: String) {
        if let att = windowAttachments.removeValue(forKey: id) {
            att.isEnabled = false
            att.removeFromParent()
        }
        windowNodes.removeValue(forKey: id)?.removeFromParent()
        grabHandles.removeValue(forKey: id)
        resizeBRHandles.removeValue(forKey: id)
        resizeBLHandles.removeValue(forKey: id)
        lastMasterStates.removeValue(forKey: id)
        targetPositions.removeValue(forKey: id)
        targetOrientations.removeValue(forKey: id)
        targetScales.removeValue(forKey: id)
        baseNodePositions.removeValue(forKey: id)
        baseNodeScales.removeValue(forKey: id)
        targetOcclusionFactor.removeValue(forKey: id)
        currentOcclusionFactor.removeValue(forKey: id)
        initializedNodes.remove(id)
    }
}
