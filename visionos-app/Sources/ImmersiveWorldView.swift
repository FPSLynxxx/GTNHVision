import SwiftUI
import RealityKit
import ARKit
import QuartzCore
import UIKit
import simd

struct ImmersiveWorldView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var windowManager: SpatialWindowManager

    @State private var windowRig = SpatialWindowRig()
    @State private var headAnchor = AnchorEntity(.head)
    @State private var activeWindowDragId: String? = nil
    @State private var activeWindowResizeId: String? = nil
    @State private var gestureTarget = Entity()
    @State private var dragStartOffset: SIMD3<Float>? = nil
    @State private var rotateStartYaw: Float? = nil
    @State private var rotateStartOffset: SIMD3<Float>? = nil
    @State private var frameSub: EventSubscription?
    @State private var skyDome: ModelEntity?
    @State private var sunLight: DirectionalLight?
    @State private var lastAppliedSky: TimeOfDay? = nil
    @State private var lastAppliedShadows: Bool? = nil
    @State private var arSession = ARKitSession()
    @State private var worldTracking = WorldTrackingProvider()
    @State private var headAnchorTask: Task<Void, Never>? = nil

    var body: some View {
        RealityView { content, attachments in
            // 1. 360-degree Procedural Sky Dome (Day / Sunset / Night)
            let dome = SkyDomeBuilder.makeSkyDomeEntity()
            content.add(dome)
            skyDome = dome

            // 2. 1:1 scale base container (strictly level with horizon)
            let container = sceneManager.immersiveContainer
            container.transform = Transform(
                scale: SIMD3<Float>(repeating: 1.0),
                rotation: simd_quatf(angle: sceneManager.immersiveYawRadians, axis: SIMD3<Float>(0, 1, 0)),
                translation: sceneManager.immersiveFlyOffset
            )
            sceneManager.attachToImmersive()
            container.removeFromParent()
            content.add(container)

            // 2b. Invisible 360-degree hollow collision cage so pinch-move & double-pinch-rotate work in every direction
            gestureTarget.name = "ImmersiveGestureTarget"
            let d: Float = 40.0
            let span: Float = 82.0
            let thick: Float = 1.0
            let walls: [ShapeResource] = [
                ShapeResource.generateBox(width: span, height: span, depth: thick).offsetBy(translation: SIMD3<Float>(0, 0, -d)),
                ShapeResource.generateBox(width: span, height: span, depth: thick).offsetBy(translation: SIMD3<Float>(0, 0,  d)),
                ShapeResource.generateBox(width: thick, height: span, depth: span).offsetBy(translation: SIMD3<Float>(-d, 0, 0)),
                ShapeResource.generateBox(width: thick, height: span, depth: span).offsetBy(translation: SIMD3<Float>( d, 0, 0)),
                ShapeResource.generateBox(width: span, height: thick, depth: span).offsetBy(translation: SIMD3<Float>(0, -d, 0)),
                ShapeResource.generateBox(width: span, height: thick, depth: span).offsetBy(translation: SIMD3<Float>(0,  d, 0))
            ]
            gestureTarget.components.set(InputTargetComponent())
            gestureTarget.components.set(CollisionComponent(shapes: walls))
            content.add(gestureTarget)

            // 2c. Mount our detached SpatialWindowManager workspace (anchored to user's actual eye height & gaze!)
            windowRig.workspaceRoot.removeFromParent()
            windowRig.workspaceRoot.position = SIMD3<Float>(0, 1.38, -1.18)
            windowRig.workspaceRoot.orientation = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
            windowRig.workspaceRoot.scale = SIMD3<Float>(repeating: 0.92)
            content.add(windowRig.workspaceRoot)

            // 2d. Head-tracked HUD Status Bar anchor so windows pinned to `.statusBar` follow your gaze cleanly!
            headAnchor.removeFromParent()
            windowRig.statusBarRoot.removeFromParent()
            windowRig.statusBarRoot.position = SIMD3<Float>(0, 0.25, -1.08)
            headAnchor.addChild(windowRig.statusBarRoot)
            content.add(headAnchor)

            windowRig.sync(
                manager: windowManager,
                attachments: attachments,
                dockPosition: SIMD3<Float>(0, -0.36, 0.04),
                sceneManager: sceneManager,
                isImmersive: true
            )

            // 3. Dynamic Time-of-Day Sun DirectionalLight
            let sun = DirectionalLight()
            sun.name = "ImmersiveSun"
            content.add(sun)
            sunLight = sun
            applySkyAndSun(force: true)

            frameSub = content.subscribe(to: SceneEvents.Update.self) { event in
                var headWorldPos: SIMD3<Float>? = nil
                if windowManager.hasWorldPinnedWindows,
                   worldTracking.state == .running,
                   let anchor = worldTracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()) {
                    let c = anchor.originFromAnchorTransform.columns.3
                    headWorldPos = SIMD3<Float>(c.x, c.y, c.z)
                }
                windowRig.stepAnimations(
                    dt: Float(event.deltaTime),
                    manager: windowManager,
                    sceneManager: sceneManager,
                    isImmersive: true,
                    headWorldPos: headWorldPos
                )
                bridge.profiler.recordFrame(
                    deltaTime: event.deltaTime,
                    activeMeshes: sceneManager.activeEntitiesCount,
                    activeTriangles: sceneManager.activeTriangles,
                    pendingMeshes: sceneManager.pendingMeshCount,
                    isImmersive: true,
                    xrayFilter: sceneManager.xrayFilter.rawValue,
                    maxY: (sceneManager.maxSubchunkY + 1) * 16
                )
            }
        } update: { _, attachments in
            sceneManager.immersiveContainer.position = sceneManager.immersiveFlyOffset
            sceneManager.immersiveContainer.orientation = simd_quatf(
                angle: sceneManager.immersiveYawRadians,
                axis: SIMD3<Float>(0, 1, 0)
            )
            windowRig.sync(
                manager: windowManager,
                attachments: attachments,
                dockPosition: SIMD3<Float>(0, -0.36, 0.04),
                sceneManager: sceneManager,
                isImmersive: true
            )
            applySkyAndSun(force: false)
        } attachments: {
            Attachment(id: SpatialWindowRig.dockAttachmentId) {
                SpatialDockPillView(
                    windowManager: windowManager,
                    bridge: bridge,
                    profiler: bridge.profiler,
                    sceneManager: sceneManager
                )
            }
            ForEach(windowManager.visibleWindows) { win in
                Attachment(id: win.id) {
                    SpatialManagedWindowView(window: win)
                        .environmentObject(bridge)
                        .environmentObject(sceneManager)
                        .environmentObject(bridge.profiler)
                        .environmentObject(windowManager)
                }
            }
        }
        .onAppear {
            windowManager.setActiveMode(.immersive)
            windowManager.onWindowClosed = { kind in
                if kind == .inspector {
                    bridge.dismissInspector()
                }
            }
            bridge.onInspectResult = { result in
                windowManager.updatePinnedCopiesIfMatching(result)
            }
            windowManager.onRecenterWorkspace = {
                recenterWorkspaceToHead(immediate: false)
            }
            startHeadTrackingAndCenterWorkspace()
        }
        // Quick gaze + single pinch: VR Tap-to-Inspect any block in 1:1 space (tap sky to dismiss unpinned WAILA)
        .simultaneousGesture(
            SpatialTapGesture()
                .targetedToAnyEntity()
                .onEnded { value in
                    if SpatialWindowRig.isWindowChromeEntity(value.entity) {
                        return
                    }
                    if value.entity.name == "ImmersiveGestureTarget" {
                        if windowManager.window(kind: .inspector)?.pinMode == .floating {
                            windowManager.close(.inspector)
                        }
                        return
                    }
                    let localPt = value.convert(value.location3D, from: .local, to: sceneManager.worldRoot)
                    let worldPt = sceneManager.worldCoordinates(
                        forWorldRootLocalPoint: SIMD3<Float>(Float(localPt.x), Float(localPt.y), Float(localPt.z))
                    )
                    bridge.sendInspectRequest(fx: worldPt.x, fy: worldPt.y, fz: worldPt.z)
                    windowManager.open(.inspector)
                }
        )
        // 1-hand pinch & drag: intercepts SpatialWindow Grab/Resize handles first, otherwise glides through the 1:1 base
        .simultaneousGesture(
            DragGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    if activeWindowDragId == nil && activeWindowResizeId == nil && dragStartOffset == nil {
                        if let winId = SpatialWindowRig.grabWindowId(from: value.entity) {
                            activeWindowDragId = winId
                            windowManager.beginDrag(id: winId)
                        } else if let target = SpatialWindowRig.resizeTarget(from: value.entity) {
                            activeWindowResizeId = target.id
                            windowManager.beginResize(id: target.id, corner: target.corner)
                        } else {
                            dragStartOffset = sceneManager.immersiveFlyOffset
                        }
                    }

                    if let winId = activeWindowDragId {
                        let d = value.convert(value.translation3D, from: .local, to: windowRig.workspaceRoot)
                        windowManager.updateDrag(id: winId, deltaWorkspace: SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z)))
                        windowRig.applyLiveTransforms(manager: windowManager)
                    } else if let winId = activeWindowResizeId {
                        let d = value.convert(value.translation3D, from: .local, to: windowRig.workspaceRoot)
                        windowManager.updateResize(id: winId, deltaWorkspace: SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z)))
                        windowRig.applyLiveTransforms(manager: windowManager)
                    } else {
                        let d = value.convert(value.translation3D, from: .local, to: .scene)
                        let delta = SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                        let sensitivity: Float = 3.5
                        let start = dragStartOffset ?? sceneManager.immersiveFlyOffset
                        sceneManager.immersiveFlyOffset = start + delta * sensitivity
                    }
                }
                .onEnded { _ in
                    if let winId = activeWindowDragId {
                        windowManager.endDrag(id: winId)
                        activeWindowDragId = nil
                    } else if let winId = activeWindowResizeId {
                        windowManager.endResize(id: winId)
                        activeWindowResizeId = nil
                    }
                    dragStartOffset = nil
                }
        )
        // 2-hand double-pinch & rotate: pivot the 1:1 world smoothly around your standing position
        .simultaneousGesture(
            RotateGesture3D(constrainedToAxis: .y)
                .targetedToAnyEntity()
                .onChanged { value in
                    if SpatialWindowRig.isWindowChromeEntity(value.entity) { return }
                    if rotateStartYaw == nil {
                        rotateStartYaw = sceneManager.immersiveYawRadians
                        rotateStartOffset = sceneManager.immersiveFlyOffset
                    }
                    let sign: Double = value.rotation.axis.y >= 0 ? 1.0 : -1.0
                    let deltaYaw = Float(value.rotation.angle.radians * sign)
                    let rotQ = simd_quatf(angle: deltaYaw, axis: SIMD3<Float>(0, 1, 0))
                    let startOffset = rotateStartOffset ?? sceneManager.immersiveFlyOffset
                    sceneManager.immersiveYawRadians = (rotateStartYaw ?? 0.0) + deltaYaw
                    sceneManager.immersiveFlyOffset = rotQ.act(startOffset)
                }
                .onEnded { _ in
                    rotateStartYaw = nil
                    rotateStartOffset = nil
                }
        )
        .onDisappear {
            headAnchorTask?.cancel()
            headAnchorTask = nil
            let sessionToStop = arSession
            Task { await sessionToStop.stop() }
            frameSub?.cancel()
            frameSub = nil
            windowRig.teardown()
            headAnchor.removeFromParent()
            sceneManager.immersiveContainer.removeFromParent()
            sceneManager.isImmersiveOpen = false
            sceneManager.attachToDiorama()
        }
        .persistentSystemOverlays(.hidden)
    }

    private func startHeadTrackingAndCenterWorkspace() {
        headAnchorTask?.cancel()
        headAnchorTask = Task { @MainActor in
            guard WorldTrackingProvider.isSupported else { return }
            do {
                try await arSession.run([worldTracking])
            } catch {
                return
            }
            for _ in 0..<40 {
                guard !Task.isCancelled else { return }
                if worldTracking.state == .running, recenterWorkspaceToHead(immediate: true) {
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    @discardableResult
    private func recenterWorkspaceToHead(immediate: Bool = false) -> Bool {
        guard worldTracking.state == .running,
              let anchor = worldTracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()) else {
            return false
        }
        let m = anchor.originFromAnchorTransform
        let headPos = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        let rawForward = SIMD3<Float>(-m.columns.2.x, 0, -m.columns.2.z)
        guard simd_length(rawForward) > 0.001 else { return false }
        let fwd = simd_normalize(rawForward)
        let yaw = atan2(-fwd.x, -fwd.z)

        let targetPos = headPos + fwd * 1.18 + SIMD3<Float>(0, -0.06, 0)
        let targetRot = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        windowRig.animateWorkspace(toPosition: targetPos, orientation: targetRot, immediate: immediate)
        return true
    }

    private func applySkyAndSun(force: Bool) {
        let tod = sceneManager.timeOfDay
        let shadows = sceneManager.immersiveShadowsEnabled
        if !force && lastAppliedSky == tod && lastAppliedShadows == shadows {
            return
        }
        if force || lastAppliedSky != tod {
            if let dome = skyDome, let tex = SkyDomeBuilder.makeSkyTexture(for: tod) {
                var mat = UnlitMaterial(color: .white)
                mat.faceCulling = .none
                mat.color = .init(texture: .init(tex))
                dome.model?.materials = [mat]
            }
        }
        lastAppliedSky = tod
        lastAppliedShadows = shadows
        if let sun = sunLight {
            switch tod {
            case .day:
                sun.light.intensity = 2600
                sun.light.color = .white
                sun.look(at: .zero, from: SIMD3<Float>(12, 22, 10), relativeTo: nil)
            case .sunset:
                sun.light.intensity = 1800
                sun.light.color = UIColor(red: 1.0, green: 0.68, blue: 0.42, alpha: 1.0)
                sun.look(at: .zero, from: SIMD3<Float>(24, 6, 8), relativeTo: nil)
            case .night:
                sun.light.intensity = 550
                sun.light.color = UIColor(red: 0.55, green: 0.66, blue: 1.0, alpha: 1.0)
                sun.look(at: .zero, from: SIMD3<Float>(-14, 18, -10), relativeTo: nil)
            }
            if shadows {
                sun.shadow = DirectionalLightComponent.Shadow(maximumDistance: 36.0, depthBias: 0.35)
            } else {
                sun.shadow = nil
            }
        }
    }
}
