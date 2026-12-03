import SwiftUI
import RealityKit
import UIKit
import simd

/// RealityKit entity synchronizer for `SpatialWindowManager`.
/// Creates and updates the 3D Grab Handle (top bar), Corner Resize Handle (bottom-right),
/// glowing cyan magnetic snap preview bar, and Dock Pill inside any `RealityView`.
@MainActor
final class SpatialWindowRig {
    static let grabPrefix = "SpatialWinGrab:"
    static let resizePrefix = "SpatialWinResize:"
    static let dockAttachmentId = "SpatialDockPill"

    let workspaceRoot = Entity()
    let statusBarRoot = Entity()
    private var windowNodes: [String: Entity] = [:]
    private var windowAttachments: [String: Entity] = [:]
    private var grabHandles: [String: ModelEntity] = [:]
    private var resizeHandles: [String: ModelEntity] = [:]
    private var lastDraggingId: String? = nil
    private var lastResizingId: String? = nil
    private let snapPreviewEntity: ModelEntity

    private static let grabBoxMesh = MeshResource.generateBox(size: SIMD3<Float>(1, 1, 1), cornerRadius: 0.45)
    private static let resizeSphereMesh = MeshResource.generateSphere(radius: 0.5)
    private static let grabCollision = CollisionComponent(shapes: [.generateBox(size: SIMD3<Float>(1.25, 2.4, 2.4))])
    private static let resizeCollision = CollisionComponent(shapes: [.generateSphere(radius: 1.4)])

    private let grabMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.78, green: 0.88, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.55))
        return m
    }()

    private let activeHandleMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.0, green: 0.90, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.92))
        return m
    }()

    private let resizeMat: UnlitMaterial = {
        var m = UnlitMaterial(color: UIColor(red: 0.65, green: 0.85, blue: 1.0, alpha: 1.0))
        m.blending = .transparent(opacity: .init(scale: 0.68))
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

    static func resizeWindowId(from entity: Entity) -> String? {
        guard entity.name.hasPrefix(resizePrefix) else { return nil }
        return String(entity.name.dropFirst(resizePrefix.count))
    }

    static func isWindowChromeEntity(_ entity: Entity) -> Bool {
        entity.name.hasPrefix(grabPrefix) || entity.name.hasPrefix(resizePrefix)
    }

    /// Syncs all managed windows (floating, docked, HUD status-bar pinned, and 3D world-object pinned),
    /// plus 3D grab/resize handles, dock pill, and magnetic snap preview bar.
    func sync(
        manager: SpatialWindowManager,
        attachments: RealityViewAttachments,
        dockPosition: SIMD3<Float>,
        sceneManager: SceneManager,
        isImmersive: Bool
    ) {
        // 1. Sync Dock Pill
        if let dock = attachments.entity(for: Self.dockAttachmentId) {
            if dock.parent !== workspaceRoot {
                workspaceRoot.addChild(dock)
            }
            dock.position = dockPosition
            dock.isEnabled = true
        }

        // Precompute horizontal side-by-side offsets for all Status Bar HUD pinned windows
        let statusWindows = manager.windows.filter { $0.isVisibleInSpace && $0.pinMode == .statusBar }
        let hudScale: Float = isImmersive ? 0.62 : 0.52
        let hudGap: Float = 0.016
        let totalHudWidth = statusWindows.reduce(Float(0)) { $0 + $1.widthMeters * hudScale }
            + Float(max(0, statusWindows.count - 1)) * hudGap
        var hudCursorX = -totalHudWidth * 0.5
        var hudPositions: [String: SIMD3<Float>] = [:]
        for sw in statusWindows {
            let w = sw.widthMeters * hudScale
            hudPositions[sw.id] = SIMD3<Float>(hudCursorX + w * 0.5, 0, 0)
            hudCursorX += w + hudGap
        }

        // 2. Sync each managed window + its 3D Grab Bar & Bottom-Right Resize Handle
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
                // Explicitly disable & detach any hidden window's attachment so zero ghost/invisible UI lingers!
                if let att = attachments.entity(for: win.id) ?? windowAttachments[win.id] {
                    att.isEnabled = false
                    att.removeFromParent()
                }
                windowAttachments.removeValue(forKey: win.id)
                continue
            }

            // Attach the SwiftUI ViewAttachmentEntity & apply dynamic GPU content scale (zero SwiftUI texture reallocation!)
            let liveScale = manager.currentScale(for: win)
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

            let curW = Float(win.baseSize.width * liveScale) / SpatialWindow.pointsPerMeter
            let curH = Float(win.totalBaseHeightPt * liveScale) / SpatialWindow.pointsPerMeter
            let hw = curW * 0.5
            let hh = curH * 0.5
            let curPos = manager.currentPosition(for: win)

            // Place node according to its SpatialPinMode (Floating / Status Bar HUD / 3D World Object)
            switch win.pinMode {
            case .floating:
                if node.parent !== workspaceRoot {
                    workspaceRoot.addChild(node)
                }
                node.components.remove(BillboardComponent.self)
                node.scale = SIMD3<Float>(repeating: 1.0)
                let zLayerBias = Float(win.zOrder % 100) * 0.0004
                node.position = SIMD3<Float>(curPos.x, curPos.y, curPos.z + zLayerBias)

            case .statusBar:
                if node.parent !== statusBarRoot {
                    statusBarRoot.addChild(node)
                }
                node.components.remove(BillboardComponent.self)
                node.scale = SIMD3<Float>(repeating: hudScale)
                node.position = hudPositions[win.id] ?? .zero

            case .worldObject(let bx, let by, let bz):
                if isImmersive {
                    if node.parent !== sceneManager.immersiveContainer {
                        sceneManager.immersiveContainer.addChild(node)
                    }
                    let worldLocal = sceneManager.localPositionInWorldRoot(x: bx, y: by, z: bz)
                    node.position = worldLocal + SIMD3<Float>(0, 1.35 + hh, 0)
                    node.scale = SIMD3<Float>(repeating: 1.25)
                } else {
                    if node.parent !== workspaceRoot {
                        workspaceRoot.addChild(node)
                    }
                    // Map the tabletop block's worldRoot position cleanly into workspaceRoot at eye-readable scale
                    let worldLocal = sceneManager.localPositionInWorldRoot(x: bx, y: by, z: bz)
                    let dioramaPos = sceneManager.dioramaContainer.convert(position: worldLocal, from: sceneManager.worldRoot)
                    let wsPos = workspaceRoot.convert(position: dioramaPos, from: sceneManager.dioramaContainer)
                    node.position = wsPos + SIMD3<Float>(0, 0.14 + hh * 0.72, 0)
                    node.scale = SIMD3<Float>(repeating: 0.72)
                }
                node.components.set(BillboardComponent())
            }

            // Top 3D Grab Handle bar (collision & mesh allocated ONCE, zero per-frame reallocs)
            let grabWidth = max(0.08, min(curW * 0.62, 0.24))
            let grabHeight: Float = 0.014
            let grabDepth: Float = 0.014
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
            grab.scale = SIMD3<Float>(grabWidth, grabHeight, grabDepth)
            grab.position = SIMD3<Float>(0, hh + 0.016, 0.004)
            if createdGrab || manager.draggingWindowId != lastDraggingId {
                grab.model?.materials = [manager.draggingWindowId == win.id ? activeHandleMat : grabMat]
            }

            // Bottom-Right 3D Corner Resize Handle (collision & mesh allocated ONCE, zero per-frame reallocs)
            let resizeSize: Float = 0.024
            let resize: ModelEntity
            let createdResize: Bool
            if let existing = resizeHandles[win.id] {
                resize = existing
                createdResize = false
            } else {
                resize = ModelEntity(mesh: Self.resizeSphereMesh, materials: [resizeMat])
                resize.name = Self.resizePrefix + win.id
                resize.components.set(InputTargetComponent())
                resize.components.set(HoverEffectComponent())
                resize.collision = Self.resizeCollision
                node.addChild(resize)
                resizeHandles[win.id] = resize
                createdResize = true
            }
            resize.scale = SIMD3<Float>(repeating: resizeSize)
            resize.position = SIMD3<Float>(hw + 0.010, -hh - 0.010, 0.008)
            if createdResize || manager.resizingWindowId != lastResizingId {
                resize.model?.materials = [manager.resizingWindowId == win.id ? activeHandleMat : resizeMat]
            }
        }
        lastDraggingId = manager.draggingWindowId
        lastResizingId = manager.resizingWindowId

        // 3. Sync live glowing cyan magnetic Snap Preview seam bar
        if let snap = manager.liveSnapPreview ?? manager.activeSnapPreview {
            snapPreviewEntity.position = SIMD3<Float>(snap.highlightCenter.x, snap.highlightCenter.y, snap.highlightCenter.z + 0.008)
            snapPreviewEntity.scale = snap.highlightSize
            snapPreviewEntity.isEnabled = true
        } else {
            snapPreviewEntity.isEnabled = false
        }
    }

    /// Ultra-fast 90 Hz direct RealityKit transform update called during Drag/Resize gestures (0.01ms, ZERO SwiftUI re-renders!).
    func applyLiveTransforms(manager: SpatialWindowManager) {
        for win in manager.windows where win.isVisibleInSpace && win.pinMode == .floating {
            guard let node = windowNodes[win.id] else { continue }
            let curPos = manager.currentPosition(for: win)
            let zLayerBias = Float(win.zOrder % 100) * 0.0004
            node.position = SIMD3<Float>(curPos.x, curPos.y, curPos.z + zLayerBias)

            if let liveScale = manager.liveScales[win.id] {
                let s = Float(liveScale)
                if let att = windowAttachments[win.id] {
                    att.scale = SIMD3<Float>(s, s, 1.0)
                }
                let curW = Float(win.baseSize.width * liveScale) / SpatialWindow.pointsPerMeter
                let curH = Float(win.totalBaseHeightPt * liveScale) / SpatialWindow.pointsPerMeter
                let hw = curW * 0.5
                let hh = curH * 0.5
                if let grab = grabHandles[win.id] {
                    let grabWidth = max(0.08, min(curW * 0.62, 0.24))
                    grab.scale = SIMD3<Float>(grabWidth, 0.014, 0.014)
                    grab.position = SIMD3<Float>(0, hh + 0.016, 0.004)
                }
                if let resize = resizeHandles[win.id] {
                    resize.position = SIMD3<Float>(hw + 0.010, -hh - 0.010, 0.008)
                }
            }
        }
        if let snap = manager.liveSnapPreview {
            snapPreviewEntity.position = SIMD3<Float>(snap.highlightCenter.x, snap.highlightCenter.y, snap.highlightCenter.z + 0.008)
            snapPreviewEntity.scale = snap.highlightSize
            snapPreviewEntity.isEnabled = true
        } else {
            snapPreviewEntity.isEnabled = false
        }
    }

    func teardown() {
        for (_, node) in windowNodes {
            node.removeFromParent()
        }
        windowNodes.removeAll()
        windowAttachments.removeAll()
        grabHandles.removeAll()
        resizeHandles.removeAll()
        workspaceRoot.removeFromParent()
        statusBarRoot.removeFromParent()
    }
}
