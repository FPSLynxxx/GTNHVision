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
    @State private var activeWindowDragId: String? = nil
    @State private var activeWindowResizeId: String? = nil
    @State private var isDraggingDockWorkspace: Bool = false
    @State private var dockDragStartWorkspacePos: SIMD3<Float>? = nil
    @State private var gestureTarget = Entity()
    @State private var dragStartTargetOffset: SIMD3<Float>? = nil
    @State private var isRotatingWorld: Bool = false
    @State private var rotateStartYaw: Float? = nil
    @State private var rotateStartOffset: SIMD3<Float>? = nil
    @State private var frameSub: EventSubscription?
    @State private var skyDome: ModelEntity?
    @State private var sunLight: DirectionalLight?
    @State private var fillLight: DirectionalLight?
    @State private var lastAppliedSky: TimeOfDay? = nil
    @State private var lastAppliedShadows: Bool? = nil
    @State private var arSession = ARKitSession()
    @State private var worldTracking = WorldTrackingProvider()
    @State private var headAnchorTask: Task<Void, Never>? = nil

    var body: some View {
        RealityView { content, attachments in
            // 1. 360-degree Procedural Sky Dome
            let dome = SkyDomeBuilder.makeSkyDomeEntity()
            content.add(dome)
            skyDome = dome

            // 2. 1:1 scale base container (strictly horizon-level for maximum VR comfort)
            let container = sceneManager.immersiveContainer
            sceneManager.immersiveFlyOffset = sceneManager.immersiveTargetFlyOffset
            sceneManager.immersiveYawRadians = sceneManager.immersiveTargetYawRadians
            container.transform = Transform(
                scale: SIMD3<Float>(repeating: 1.0),
                rotation: simd_quatf(angle: sceneManager.immersiveYawRadians, axis: SIMD3<Float>(0, 1, 0)),
                translation: sceneManager.immersiveFlyOffset
            )
            sceneManager.attachToImmersive()
            container.removeFromParent()
            content.add(container)

            // 2b. Invisible 360-degree hollow collision cage so grab-and-pull works smoothly in every direction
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

            // 2c. Mount SpatialWindowManager workspace at Apple HIG comfortable 1.42m reading distance
            windowRig.workspaceRoot.removeFromParent()
            windowRig.workspaceRoot.position = SIMD3<Float>(0, 1.38, -1.42)
            windowRig.workspaceRoot.orientation = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
            windowRig.workspaceRoot.scale = SIMD3<Float>(repeating: 1.0)
            content.add(windowRig.workspaceRoot)

            // 2d. Room-anchored lazy-follow HUD Status Bar (Apple HIG: avoids fatiguing rigid head-locking!)
            windowRig.statusBarRoot.removeFromParent()
            windowRig.statusBarRoot.position = SIMD3<Float>(0, 1.68, -1.32)
            content.add(windowRig.statusBarRoot)

            windowRig.sync(
                manager: windowManager,
                attachments: attachments,
                dockPosition: SIMD3<Float>(0, -0.44, 0.04),
                sceneManager: sceneManager,
                isImmersive: true,
                force: true
            )

            let sun = DirectionalLight()
            sun.name = "ImmersiveSun"
            content.add(sun)
            sunLight = sun

            // Opposite soft sky/bounce fill light so shadowed North/West/Bottom block faces never turn pitch black!
            let fill = DirectionalLight()
            fill.name = "ImmersiveFillLight"
            fill.look(at: .zero, from: SIMD3<Float>(-16, 12, -14), relativeTo: nil)
            content.add(fill)
            fillLight = fill
            applySkyAndSun(force: true)

            frameSub = content.subscribe(to: SceneEvents.Update.self) { event in
                let dt = Float(min(max(event.deltaTime, 0.001), 0.05))

                // 1. Silky critically-damped 1:1 world locomotion & smooth Fly/Snap glides
                let moveAlpha = 1.0 - exp(-12.5 * dt)
                if simd_distance(sceneManager.immersiveFlyOffset, sceneManager.immersiveTargetFlyOffset) > 0.001 {
                    sceneManager.immersiveFlyOffset = simd_mix(
                        sceneManager.immersiveFlyOffset,
                        sceneManager.immersiveTargetFlyOffset,
                        SIMD3<Float>(repeating: moveAlpha)
                    )
                    sceneManager.immersiveContainer.position = sceneManager.immersiveFlyOffset
                }
                let yawDiff = sceneManager.immersiveTargetYawRadians - sceneManager.immersiveYawRadians
                if abs(yawDiff) > 0.0005 {
                    sceneManager.immersiveYawRadians += yawDiff * moveAlpha
                    sceneManager.immersiveContainer.orientation = simd_quatf(
                        angle: sceneManager.immersiveYawRadians,
                        axis: SIMD3<Float>(0, 1, 0)
                    )
                }

                // 2. Query head pose for gaze-relative fly pad, lazy-follow HUD shelf, and 3D pin scaling
                var headWorldPos: SIMD3<Float>? = nil
                if worldTracking.state == .running,
                   let anchor = worldTracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()) {
                    let m = anchor.originFromAnchorTransform
                    let hPos = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
                    headWorldPos = hPos
                    let rawFwd = SIMD3<Float>(-m.columns.2.x, 0, -m.columns.2.z)
                    if simd_length(rawFwd) > 0.001 {
                        let fwd = simd_normalize(rawFwd)
                        let hYaw = atan2(-fwd.x, -fwd.z)
                        sceneManager.latestHeadYawRadians = hYaw
                        if windowManager.hasStatusBarWindows {
                            windowRig.updateLazyFollowStatusBar(headPos: hPos, headForwardXZ: fwd, headYaw: hYaw)
                        }
                    }
                }

                // 3. Step auto-sleeping window springs & distance-adaptive 3D pin scaling
                windowRig.stepAnimations(
                    dt: dt,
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
                    xrayFilter: "\(sceneManager.xrayFilter.rawValue)|\(sceneManager.renderPipelineTag)",
                    maxY: (sceneManager.maxSubchunkY + 1) * 16
                )
            }
        } update: { _, attachments in
            windowRig.sync(
                manager: windowManager,
                attachments: attachments,
                dockPosition: SIMD3<Float>(0, -0.44, 0.04),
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
            bridge.onValidateResult = { result in
                windowManager.applyValidationResult(result)
            }
            bridge.onConnected = {
                windowManager.validatePersistedLockedElements(using: bridge)
            }
            if bridge.isConnected {
                windowManager.validatePersistedLockedElements(using: bridge)
            }
            windowManager.onRecenterWorkspace = {
                recenterWorkspaceToHead(immediate: false)
            }
            startHeadTrackingAndCenterWorkspace()
        }
        // Quick gaze + pinch: VR Tap-to-Inspect any block in 1:1 space
        .simultaneousGesture(
            SpatialTapGesture()
                .targetedToAnyEntity()
                .onEnded { value in
                    if SpatialWindowRig.isWindowChromeEntity(value.entity) { return }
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
        // 1-hand pinch & pull: intercepts Taskbar/Window handles first, otherwise silky damped Grab-and-Pull 1:1 locomotion
        .simultaneousGesture(
            DragGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    if activeWindowDragId == nil && activeWindowResizeId == nil && !isDraggingDockWorkspace && dragStartTargetOffset == nil {
                        if SpatialWindowRig.isDockGrabEntity(value.entity) {
                            isDraggingDockWorkspace = true
                            dockDragStartWorkspacePos = windowRig.workspaceRoot.position
                            windowRig.isDraggingDock = true
                        } else if let winId = SpatialWindowRig.grabWindowId(from: value.entity) {
                            activeWindowDragId = winId
                            windowManager.beginDrag(id: winId)
                        } else if let target = SpatialWindowRig.resizeTarget(from: value.entity) {
                            activeWindowResizeId = target.id
                            windowManager.beginResize(id: target.id, corner: target.corner)
                        } else if !isRotatingWorld {
                            dragStartTargetOffset = sceneManager.immersiveTargetFlyOffset
                        }
                    }

                    if isDraggingDockWorkspace, let startWs = dockDragStartWorkspacePos {
                        let d = value.convert(value.translation3D, from: .local, to: .scene)
                        let proposed = startWs + SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                        var headPivot = SIMD3<Float>(0, 1.42, 0)
                        if worldTracking.state == .running,
                           let anchor = worldTracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()) {
                            let m = anchor.originFromAnchorTransform
                            headPivot = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
                        }
                        windowRig.orbitWorkspace(around: headPivot, to: proposed, minRadius: 0.95, maxRadius: 2.55)
                    } else if let winId = activeWindowDragId {
                        let d = value.convert(value.translation3D, from: .local, to: windowRig.workspaceRoot)
                        windowManager.updateDrag(id: winId, deltaWorkspace: SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z)))
                        windowRig.applyLiveTransforms(manager: windowManager)
                    } else if let winId = activeWindowResizeId {
                        let d = value.convert(value.translation3D, from: .local, to: windowRig.workspaceRoot)
                        windowManager.updateResize(id: winId, deltaWorkspace: SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z)))
                        windowRig.applyLiveTransforms(manager: windowManager)
                    } else if !isRotatingWorld, let start = dragStartTargetOffset {
                        let d = value.convert(value.translation3D, from: .local, to: .scene)
                        let delta = SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                        // Ergonomic grab-and-pull: slightly calmer vertical gain so horizontal gliding stays effortless
                        let scaled = SIMD3<Float>(delta.x * 4.2, delta.y * 2.8, delta.z * 4.2)
                        sceneManager.immersiveTargetFlyOffset = start + scaled
                    }
                }
                .onEnded { value in
                    if isDraggingDockWorkspace {
                        isDraggingDockWorkspace = false
                        dockDragStartWorkspacePos = nil
                        windowRig.isDraggingDock = false
                    } else if let winId = activeWindowDragId {
                        windowManager.endDrag(id: winId)
                        activeWindowDragId = nil
                    } else if let winId = activeWindowResizeId {
                        windowManager.endResize(id: winId)
                        activeWindowResizeId = nil
                    } else if !isRotatingWorld, dragStartTargetOffset != nil {
                        // Subtle comfort coast on release so locomotion glides smoothly to rest
                        let pred = value.convert(value.predictedEndTranslation3D, from: .local, to: .scene)
                        let cur = value.convert(value.translation3D, from: .local, to: .scene)
                        let extra = SIMD3<Float>(Float(pred.x - cur.x), Float(pred.y - cur.y), Float(pred.z - cur.z))
                        let clampedCoast = simd_clamp(extra * 1.4, SIMD3<Float>(repeating: -1.8), SIMD3<Float>(repeating: 1.8))
                        sceneManager.immersiveTargetFlyOffset += clampedCoast
                    }
                    dragStartTargetOffset = nil
                }
        )
        // 2-hand rotate: smoothly pivot the 1:1 world around your standing position without fighting 1-hand drag
        .simultaneousGesture(
            RotateGesture3D(constrainedToAxis: .y)
                .targetedToAnyEntity()
                .onChanged { value in
                    if SpatialWindowRig.isWindowChromeEntity(value.entity) { return }
                    isRotatingWorld = true
                    dragStartTargetOffset = nil
                    if rotateStartYaw == nil {
                        rotateStartYaw = sceneManager.immersiveTargetYawRadians
                        rotateStartOffset = sceneManager.immersiveTargetFlyOffset
                    }
                    let sign: Double = value.rotation.axis.y >= 0 ? 1.0 : -1.0
                    let deltaYaw = Float(value.rotation.angle.radians * sign)
                    let rotQ = simd_quatf(angle: deltaYaw, axis: SIMD3<Float>(0, 1, 0))
                    let startOffset = rotateStartOffset ?? sceneManager.immersiveTargetFlyOffset
                    sceneManager.immersiveTargetYawRadians = (rotateStartYaw ?? 0.0) + deltaYaw
                    sceneManager.immersiveTargetFlyOffset = rotQ.act(startOffset)
                }
                .onEnded { _ in
                    isRotatingWorld = false
                    rotateStartYaw = nil
                    rotateStartOffset = nil
                }
        )
        .onDisappear {
            headAnchorTask?.cancel()
            headAnchorTask = nil
            let sessionToStop = arSession
            Task { sessionToStop.stop() }
            frameSub?.cancel()
            frameSub = nil
            windowRig.teardown()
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

        // Ergonomic Apple HIG 1.42m reading distance right in front of the user's natural line of sight
        let targetPos = headPos + fwd * 1.42 + SIMD3<Float>(0, -0.05, 0)
        let targetRot = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        windowRig.animateWorkspace(toPosition: targetPos, orientation: targetRot, immediate: immediate)
        windowRig.updateLazyFollowStatusBar(headPos: headPos, headForwardXZ: fwd, headYaw: yaw, force: immediate)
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
                sun.light.intensity = 2400
                sun.light.color = .white
                sun.look(at: .zero, from: SIMD3<Float>(12, 22, 10), relativeTo: nil)
                fillLight?.light.intensity = 1250
                fillLight?.light.color = UIColor(red: 0.86, green: 0.91, blue: 1.0, alpha: 1.0)
            case .sunset:
                sun.light.intensity = 1750
                sun.light.color = UIColor(red: 1.0, green: 0.68, blue: 0.42, alpha: 1.0)
                sun.look(at: .zero, from: SIMD3<Float>(24, 6, 8), relativeTo: nil)
                fillLight?.light.intensity = 880
                fillLight?.light.color = UIColor(red: 0.72, green: 0.66, blue: 0.92, alpha: 1.0)
            case .night:
                sun.light.intensity = 580
                sun.light.color = UIColor(red: 0.55, green: 0.66, blue: 1.0, alpha: 1.0)
                sun.look(at: .zero, from: SIMD3<Float>(-14, 18, -10), relativeTo: nil)
                fillLight?.light.intensity = 420
                fillLight?.light.color = UIColor(red: 0.45, green: 0.54, blue: 0.82, alpha: 1.0)
            }
            if shadows {
                sun.shadow = DirectionalLightComponent.Shadow(maximumDistance: 36.0, depthBias: 0.35)
            } else {
                sun.shadow = nil
            }
        }
    }
}
