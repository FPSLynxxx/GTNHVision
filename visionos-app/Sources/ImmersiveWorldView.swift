import SwiftUI
import RealityKit
import ARKit
import QuartzCore
import UIKit
import simd

/// Unified Unbounded Mixed-Reality Tabletop + 1:1 Walk-Inside Space (Apple visionOS HIG):
/// - Zero volumetric bounding-box culling: scale seamlessly from `0.005x` miniature tabletop to `1.0x` walk-inside!
/// - Option 1 Auto-Facing Front Edge Pill: hovers cleanly at the front rim facing your head (never under your feet)
///   and auto-hides whenever you zoom in or step inside the base footprint.
/// - Live `.mixed` Passthrough <-> `.progressive` Minecraft Sky Dome toggle.
struct ImmersiveWorldView: View {
    @Binding var immersionStyle: ImmersionStyle
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var windowManager: SpatialWindowManager
    @EnvironmentObject private var dashboardStore: CustomDashboardStore

    private static let frontPillAttachmentId = "TabletopFrontPill"
    private static let frontPillGrabName = "TabletopFrontPillGrab"

    @State private var windowRig = SpatialWindowRig()
    @State private var activeWindowDragId: String? = nil
    @State private var activeWindowResizeId: String? = nil
    @State private var isDraggingDockWorkspace: Bool = false
    @State private var dockDragStartWorkspacePos: SIMD3<Float>? = nil
    @State private var isDraggingFrontPill: Bool = false
    @State private var frontPillRoot = Entity()
    @State private var frontPillGrabEntity: ModelEntity? = nil
    @State private var gestureTarget = Entity()
    @State private var dragStartTargetOffset: SIMD3<Float>? = nil
    @State private var isRotatingWorld: Bool = false
    @State private var rotateStartYaw: Float? = nil
    @State private var rotateStartOffset: SIMD3<Float>? = nil
    @State private var isMagnifyingWorld: Bool = false
    @State private var magnifyStartScale: Float? = nil
    @State private var magnifyStartOffset: SIMD3<Float>? = nil
    @State private var magnifyPivotWorld: SIMD3<Float> = SIMD3<Float>(0, 1.15, -1.15)
    @State private var frameSub: EventSubscription?
    @State private var skyDome: ModelEntity?
    @State private var weatherEmitterRoot = Entity()
    @State private var sunLight: DirectionalLight?
    @State private var fillLight: DirectionalLight?
    @State private var lastAppliedTimeBucket: Int = -1
    @State private var lastAppliedWeather: WeatherKind? = nil
    @State private var lastAppliedWeatherFx: Bool? = nil
    @State private var lastAppliedShadows: Bool? = nil
    @State private var lastAppliedPassthrough: Bool? = nil
    @State private var lastAppliedDim: Int32? = nil
    @State private var hasInitializedTablePose: Bool = false
    @State private var latestHeadWorldPos: SIMD3<Float> = SIMD3<Float>(0, 1.45, 0)
    @State private var latestHeadForwardXZ: SIMD3<Float> = SIMD3<Float>(0, 0, -1)
    @State private var arSession = ARKitSession()
    @State private var worldTracking = WorldTrackingProvider()
    @State private var headAnchorTask: Task<Void, Never>? = nil

    var body: some View {
        RealityView { content, attachments in
            // 1. 360-degree Procedural Sky Dome (hidden by default in `.mixed` Passthrough mode!)
            let dome = SkyDomeBuilder.makeSkyDomeEntity()
            dome.isEnabled = !sceneManager.usePassthrough
            content.add(dome)
            skyDome = dome

            // 1b. Lightweight 90 fps RealityKit Weather FX emitter (Rain / Storm / Snow)
            weatherEmitterRoot.name = "ImmersiveWeatherFX"
            weatherEmitterRoot.position = SIMD3<Float>(0, 8.5, 0)
            weatherEmitterRoot.removeFromParent()
            content.add(weatherEmitterRoot)

            // 2. Unbounded world container (scales continuously 0.005x miniature <-> 1.0x full walk-inside!)
            let container = sceneManager.immersiveContainer
            if !hasInitializedTablePose {
                sceneManager.mixedSpaceScale = 0.022
                sceneManager.mixedSpaceTargetScale = 0.022
                sceneManager.isMixedTabletopMode = true
                sceneManager.immersiveFlyOffset = SIMD3<Float>(0, 1.06, -1.18)
                sceneManager.immersiveTargetFlyOffset = SIMD3<Float>(0, 1.06, -1.18)
                sceneManager.immersiveYawRadians = 0.0
                sceneManager.immersiveTargetYawRadians = 0.0
            }
            container.transform = Transform(
                scale: SIMD3<Float>(repeating: sceneManager.mixedSpaceScale),
                rotation: simd_quatf(angle: sceneManager.immersiveYawRadians, axis: SIMD3<Float>(0, 1, 0)),
                translation: sceneManager.immersiveFlyOffset
            )
            sceneManager.attachToImmersive()
            container.removeFromParent()
            content.add(container)

            // 2a. Option 1 Auto-Facing Front Edge Pill (sits at front rim facing user, NEVER under feet, auto-hides inside!)
            frontPillRoot.name = "TabletopFrontPillRoot"
            frontPillRoot.removeFromParent()
            content.add(frontPillRoot)
            mountFrontPill(attachments: attachments)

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

            // 2c. Mount SpatialWindowManager workspace at Apple HIG comfortable 1.48m reading distance
            windowRig.workspaceRoot.removeFromParent()
            windowRig.workspaceRoot.position = SIMD3<Float>(0, 1.38, -1.48)
            windowRig.workspaceRoot.orientation = simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
            windowRig.workspaceRoot.scale = SIMD3<Float>(repeating: 1.0)
            content.add(windowRig.workspaceRoot)

            // 2d. Room-anchored lazy-follow HUD Status Bar (Apple HIG: avoids fatiguing rigid head-locking!)
            windowRig.statusBarRoot.removeFromParent()
            windowRig.statusBarRoot.position = SIMD3<Float>(0, 1.68, -1.36)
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

            let fill = DirectionalLight()
            fill.name = "ImmersiveFillLight"
            fill.look(at: .zero, from: SIMD3<Float>(-16, 12, -14), relativeTo: nil)
            content.add(fill)
            fillLight = fill
            applySkyAndSun(force: true)

            frameSub = content.subscribe(to: SceneEvents.Update.self) { event in
                let dt = Float(min(max(event.deltaTime, 0.001), 0.05))
                let moveAlpha = 1.0 - exp(-12.5 * dt)

                // 1. Silky critically-damped world translation, rotation & continuous tabletop <-> 1:1 scale!
                var transformDirty = false
                if simd_distance(sceneManager.immersiveFlyOffset, sceneManager.immersiveTargetFlyOffset) > 0.0008 {
                    sceneManager.immersiveFlyOffset = simd_mix(
                        sceneManager.immersiveFlyOffset,
                        sceneManager.immersiveTargetFlyOffset,
                        SIMD3<Float>(repeating: moveAlpha)
                    )
                    transformDirty = true
                }
                let yawDiff = sceneManager.immersiveTargetYawRadians - sceneManager.immersiveYawRadians
                if abs(yawDiff) > 0.0005 {
                    sceneManager.immersiveYawRadians += yawDiff * moveAlpha
                    transformDirty = true
                }
                let scaleDiff = sceneManager.mixedSpaceTargetScale - sceneManager.mixedSpaceScale
                if abs(scaleDiff) > 0.0002 {
                    sceneManager.mixedSpaceScale += scaleDiff * moveAlpha
                    transformDirty = true
                    let nowTabletop = sceneManager.mixedSpaceScale < 0.36
                    if sceneManager.isMixedTabletopMode != nowTabletop {
                        sceneManager.isMixedTabletopMode = nowTabletop
                    }
                }
                if transformDirty {
                    sceneManager.immersiveContainer.transform = Transform(
                        scale: SIMD3<Float>(repeating: sceneManager.mixedSpaceScale),
                        rotation: simd_quatf(angle: sceneManager.immersiveYawRadians, axis: SIMD3<Float>(0, 1, 0)),
                        translation: sceneManager.immersiveFlyOffset
                    )
                }

                // 2. Query head pose for gaze-relative fly pad, Auto-Facing Front Pill, lazy-follow HUD & 3D pin scaling
                var headWorldPos: SIMD3<Float>? = nil
                if worldTracking.state == .running,
                   let anchor = worldTracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()) {
                    let m = anchor.originFromAnchorTransform
                    let hPos = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
                    headWorldPos = hPos
                    latestHeadWorldPos = hPos
                    let rawFwd = SIMD3<Float>(-m.columns.2.x, 0, -m.columns.2.z)
                    if simd_length(rawFwd) > 0.001 {
                        let fwd = simd_normalize(rawFwd)
                        latestHeadForwardXZ = fwd
                        let hYaw = atan2(-fwd.x, -fwd.z)
                        sceneManager.latestHeadYawRadians = hYaw
                        if windowManager.hasStatusBarWindows {
                            windowRig.updateLazyFollowStatusBar(headPos: hPos, headForwardXZ: fwd, headYaw: hYaw)
                        }
                    }
                }

                // 3. Position Option 1 Auto-Facing Front Edge Pill (auto-hides cleanly when zoomed in / stepped inside!)
                updateAutoFacingFrontPill(headPos: headWorldPos ?? latestHeadWorldPos)

                // 4. Step auto-sleeping window springs, world beacon animations & 90 fps telemetry
                windowRig.stepAnimations(
                    dt: dt,
                    manager: windowManager,
                    sceneManager: sceneManager,
                    isImmersive: true,
                    headWorldPos: headWorldPos
                )
                sceneManager.stepWorldAnimations(dt: dt)

                bridge.profiler.recordFrame(
                    deltaTime: event.deltaTime,
                    activeMeshes: sceneManager.activeEntitiesCount,
                    activeTriangles: sceneManager.activeTriangles,
                    pendingMeshes: sceneManager.pendingMeshCount,
                    isImmersive: !sceneManager.isMixedTabletopMode,
                    xrayFilter: "\(sceneManager.xrayFilter.rawValue)|\(sceneManager.renderPipelineTag)",
                    maxY: (sceneManager.maxSubchunkY + 1) * 16
                )
            }
        } update: { _, attachments in
            mountFrontPill(attachments: attachments)
            windowRig.sync(
                manager: windowManager,
                attachments: attachments,
                dockPosition: SIMD3<Float>(0, -0.44, 0.04),
                sceneManager: sceneManager,
                isImmersive: true
            )
            applySkyAndSun(force: false)
        } attachments: {
            Attachment(id: Self.frontPillAttachmentId) {
                TabletopFrontEdgePillView(
                    onEnterFullScale: { toggleTabletopAndFullScale() },
                    onResetTable: { resetTabletopInFrontOfUser(immediate: false) }
                )
            }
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
                        .environmentObject(dashboardStore)
                }
            }
        }
        .onChange(of: sceneManager.usePassthrough) { _, isPassthrough in
            immersionStyle = isPassthrough
                ? .mixed
                : .progressive(0.0...1.0, initialAmount: 1.0)
            applySkyAndSun(force: true)
        }
        .onAppear {
            sceneManager.isImmersiveOpen = true
            immersionStyle = sceneManager.usePassthrough
                ? .mixed
                : .progressive(0.0...1.0, initialAmount: 1.0)
            windowManager.setActiveMode(.immersive)
            windowManager.onWindowClosed = { kind in
                if kind == .inspector {
                    bridge.dismissInspector()
                }
            }
            bridge.onInspectResult = { result in
                windowManager.updatePinnedCopiesIfMatching(result)
                dashboardStore.recordBlockInspect(result)
            }
            bridge.onTelemetryTick = { tick in
                dashboardStore.recordTelemetry(tick, alertCount: sceneManager.alertBeacons.count)
                let assigned = dashboardStore.allAssignedBlockCoords
                if !assigned.isEmpty {
                    bridge.sendWidgetPoll(coords: assigned)
                }
            }
            bridge.onWidgetPollResult = { metrics in
                dashboardStore.recordPolledBlockMetrics(metrics)
            }
            bridge.onSelfTestRequested = {
                OnDeviceSelfTest.run(
                    bridge: bridge,
                    sceneManager: sceneManager,
                    windowManager: windowManager,
                    dashboardStore: dashboardStore
                )
            }
            bridge.onValidateResult = { result in
                windowManager.applyValidationResult(result)
            }
            bridge.onConnected = {
                windowManager.validatePersistedLockedElements(using: bridge)
            }
            if bridge.isConnected {
                windowManager.validatePersistedLockedElements(using: bridge)
            } else {
                bridge.connect()
            }
            windowManager.onRecenterWorkspace = {
                recenterWorkspaceToHead(immediate: false)
            }
            sceneManager.onToggleTabletopFullScale = {
                toggleTabletopAndFullScale()
            }
            sceneManager.onResetMixedTabletop = {
                resetTabletopInFrontOfUser(immediate: false)
            }
            startHeadTrackingAndCenterWorkspace()
        }
        // Quick gaze + pinch: VR Tap-to-Inspect any Minecraft block (strictly ignores Window Chrome & Front Pill!)
        .simultaneousGesture(
            SpatialTapGesture()
                .targetedToAnyEntity()
                .onEnded { value in
                    if isReservedChromeOrPill(value.entity) { return }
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
        // 1-hand pinch & drag: Taskbar -> Window Bar -> Window Resize -> Front Pill -> World/Table Move
        .simultaneousGesture(
            DragGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    if activeWindowDragId == nil
                        && activeWindowResizeId == nil
                        && !isDraggingDockWorkspace
                        && !isDraggingFrontPill
                        && dragStartTargetOffset == nil {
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
                        } else if isFrontPillEntity(value.entity) {
                            isDraggingFrontPill = true
                            dragStartTargetOffset = sceneManager.immersiveTargetFlyOffset
                        } else if !isRotatingWorld && !isMagnifyingWorld {
                            dragStartTargetOffset = sceneManager.immersiveTargetFlyOffset
                        }
                    }

                    if isDraggingDockWorkspace, let startWs = dockDragStartWorkspacePos {
                        let d = value.convert(value.translation3D, from: .local, to: .scene)
                        let proposed = startWs + SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                        windowRig.orbitWorkspace(around: latestHeadWorldPos, to: proposed, minRadius: 0.95, maxRadius: 2.55)
                    } else if let winId = activeWindowDragId {
                        let d = value.convert(value.translation3D, from: .local, to: windowRig.workspaceRoot)
                        windowManager.updateDrag(id: winId, deltaWorkspace: SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z)))
                        windowRig.applyLiveTransforms(manager: windowManager)
                    } else if let winId = activeWindowResizeId {
                        let d = value.convert(value.translation3D, from: .local, to: windowRig.workspaceRoot)
                        windowManager.updateResize(id: winId, deltaWorkspace: SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z)))
                        windowRig.applyLiveTransforms(manager: windowManager)
                    } else if isDraggingFrontPill, let start = dragStartTargetOffset {
                        // Exact 1:1 physical hand movement when grabbing the Front Edge Pill!
                        let d = value.convert(value.translation3D, from: .local, to: .scene)
                        sceneManager.immersiveTargetFlyOffset = start + SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                    } else if !isRotatingWorld && !isMagnifyingWorld, let start = dragStartTargetOffset {
                        let d = value.convert(value.translation3D, from: .local, to: .scene)
                        let delta = SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                        if sceneManager.mixedSpaceScale < 0.35 {
                            // Calm 1:1 direct tabletop move when scaled as a miniature hologram
                            sceneManager.immersiveTargetFlyOffset = start + delta * 1.15
                        } else {
                            // Ergonomic 1:1 walk-inside grab-and-pull locomotion
                            sceneManager.immersiveTargetFlyOffset = start + SIMD3<Float>(delta.x * 4.0, delta.y * 2.6, delta.z * 4.0)
                        }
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
                    } else if isDraggingFrontPill {
                        isDraggingFrontPill = false
                    } else if !isRotatingWorld && !isMagnifyingWorld, dragStartTargetOffset != nil, sceneManager.mixedSpaceScale >= 0.35 {
                        // Gentle comfort coast ONLY in full 1:1 walk-inside locomotion (never slides miniature tabletop!)
                        let pred = value.convert(value.predictedEndTranslation3D, from: .local, to: .scene)
                        let cur = value.convert(value.translation3D, from: .local, to: .scene)
                        let extra = SIMD3<Float>(Float(pred.x - cur.x), Float(pred.y - cur.y), Float(pred.z - cur.z))
                        let clampedCoast = simd_clamp(extra * 1.3, SIMD3<Float>(repeating: -1.6), SIMD3<Float>(repeating: 1.6))
                        sceneManager.immersiveTargetFlyOffset += clampedCoast
                    }
                    dragStartTargetOffset = nil
                }
        )
        // 2-hand magnify: smoothly scale continuously from 0.005x miniature tabletop -> 1.0x walk-inside (zero culling!)
        .simultaneousGesture(
            MagnifyGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    if isReservedChromeOrPill(value.entity) { return }
                    isMagnifyingWorld = true
                    dragStartTargetOffset = nil
                    if magnifyStartScale == nil {
                        magnifyStartScale = sceneManager.mixedSpaceTargetScale
                        magnifyStartOffset = sceneManager.immersiveTargetFlyOffset
                        // Pivot around the ergonomic front focal point so zooming in pulls your base smoothly around you!
                        magnifyPivotWorld = latestHeadWorldPos + latestHeadForwardXZ * 0.85 + SIMD3<Float>(0, -0.18, 0)
                    }
                    let baseScale = magnifyStartScale ?? sceneManager.mixedSpaceTargetScale
                    let baseOffset = magnifyStartOffset ?? sceneManager.immersiveTargetFlyOffset
                    let nextScale = min(max(baseScale * Float(value.magnification), 0.005), 1.0)
                    let ratio = nextScale / max(baseScale, 0.0001)
                    sceneManager.mixedSpaceTargetScale = nextScale
                    sceneManager.immersiveTargetFlyOffset = magnifyPivotWorld + (baseOffset - magnifyPivotWorld) * ratio
                }
                .onEnded { _ in
                    isMagnifyingWorld = false
                    magnifyStartScale = nil
                    magnifyStartOffset = nil
                }
        )
        // 2-hand rotate: smoothly pivot the tabletop / 1:1 base around Y without fighting drag or window chrome
        .simultaneousGesture(
            RotateGesture3D(constrainedToAxis: .y)
                .targetedToAnyEntity()
                .onChanged { value in
                    if isReservedChromeOrPill(value.entity) { return }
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
                    let pivot = (sceneManager.mixedSpaceScale < 0.35) ? startOffset : latestHeadWorldPos
                    sceneManager.immersiveTargetYawRadians = (rotateStartYaw ?? 0.0) + deltaYaw
                    sceneManager.immersiveTargetFlyOffset = pivot + rotQ.act(startOffset - pivot)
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
            frontPillRoot.removeFromParent()
            frontPillGrabEntity = nil
            sceneManager.immersiveContainer.removeFromParent()
            sceneManager.isImmersiveOpen = false
            sceneManager.onToggleTabletopFullScale = nil
            sceneManager.onResetMixedTabletop = nil
            sceneManager.attachToDiorama()
        }
        .persistentSystemOverlays(.hidden)
    }

    // MARK: - Option 1 Auto-Facing Front Edge Pill Helpers

    private func isFrontPillEntity(_ entity: Entity) -> Bool {
        var cur: Entity? = entity
        while let e = cur {
            if e.name == Self.frontPillGrabName || e.name == "TabletopFrontPillRoot" {
                return true
            }
            cur = e.parent
        }
        return false
    }

    private func isReservedChromeOrPill(_ entity: Entity) -> Bool {
        SpatialWindowRig.isWindowChromeEntity(entity) || isFrontPillEntity(entity)
    }

    private func mountFrontPill(attachments: RealityViewAttachments) {
        if let pillAtt = attachments.entity(for: Self.frontPillAttachmentId) {
            if pillAtt.parent !== frontPillRoot {
                frontPillRoot.addChild(pillAtt)
            }
            pillAtt.position = .zero
            pillAtt.isEnabled = true
        }
        if frontPillGrabEntity == nil {
            // Subtle slim Apple HIG grab capsule positioned cleanly directly below the Front Edge Pill
            var mat = UnlitMaterial(color: UIColor(red: 0.65, green: 0.90, blue: 1.0, alpha: 1.0))
            mat.blending = .transparent(opacity: .init(scale: 0.48))
            let grab = ModelEntity(
                mesh: .generateBox(size: SIMD3<Float>(0.14, 0.009, 0.009), cornerRadius: 0.0045),
                materials: [mat]
            )
            grab.name = Self.frontPillGrabName
            grab.position = SIMD3<Float>(0, -0.044, 0.004)
            grab.components.set(InputTargetComponent())
            grab.components.set(HoverEffectComponent())
            grab.collision = CollisionComponent(shapes: [.generateBox(size: SIMD3<Float>(0.24, 0.055, 0.04))])
            frontPillRoot.addChild(grab)
            frontPillGrabEntity = grab
        }
    }

    private func updateAutoFacingFrontPill(headPos: SIMD3<Float>) {
        let scale = sceneManager.mixedSpaceScale
        let baseCenter = sceneManager.immersiveFlyOffset
        let toHeadXZ = SIMD2<Float>(headPos.x - baseCenter.x, headPos.z - baseCenter.z)
        let horizDist = simd_length(toHeadXZ)

        // Compute the ACTUAL rendered world bounding box so the pill NEVER gets buried inside tall/wide bases!
        let bounds = sceneManager.worldRoot.visualBounds(relativeTo: nil)
        let ext = bounds.extents
        let realHalfX = max(ext.x * 0.5, 0.25)
        let realHalfZ = max(ext.z * 0.5, 0.25)
        let dirXZ = horizDist > 0.05 ? (toHeadXZ / horizDist) : SIMD2<Float>(0, 1)
        // Exact ray-projected extent of the bounding box toward the user's head + generous 16cm exterior clearance!
        let projectedBoxExtent = abs(dirXZ.x) * realHalfX + abs(dirXZ.y) * realHalfZ
        let boundsCenterXZ = SIMD2<Float>(bounds.center.x, bounds.center.z)
        let distFromBoundsCenter = simd_length(SIMD2<Float>(headPos.x - boundsCenterXZ.x, headPos.z - boundsCenterXZ.y))

        // Auto-hide cleanly whenever zoomed in past tabletop (>0.32x) OR head enters/leans into the base!
        let shouldShow = (scale <= 0.32) && (distFromBoundsCenter > projectedBoxExtent + 0.22)
        frontPillRoot.isEnabled = shouldShow
        guard shouldShow, horizDist > 0.05 else { return }

        // Always place strictly OUTSIDE the outermost block facing the user, never clamped inside the model!
        let rimDist = min(projectedBoxExtent + 0.16, max(projectedBoxExtent + 0.08, distFromBoundsCenter - 0.42))
        let pillX = boundsCenterXZ.x + dirXZ.x * rimDist
        let pillZ = boundsCenterXZ.y + dirXZ.y * rimDist
        // Position cleanly just below the tabletop front rim (clamped to comfortable chest/waist reach)
        let preferredY = bounds.min.y - 0.05
        let pillY = min(max(preferredY, headPos.y - 0.52), headPos.y - 0.14)

        frontPillRoot.position = SIMD3<Float>(pillX, pillY, pillZ)
        let yaw = atan2(dirXZ.x, dirXZ.y)
        let tiltUp = simd_quatf(angle: -0.22, axis: SIMD3<Float>(1, 0, 0))
        frontPillRoot.orientation = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0)) * tiltUp
    }

    private func toggleTabletopAndFullScale() {
        if sceneManager.mixedSpaceTargetScale < 0.45 {
            // Smoothly expand from Tabletop miniature -> 1:1 Walk-Inside right around the user!
            sceneManager.mixedSpaceTargetScale = 1.0
            sceneManager.isMixedTabletopMode = false
            sceneManager.snapImmersiveToPlayer()
        } else {
            // Smoothly shrink from 1:1 Walk-Inside -> ergonomic Passthrough Tabletop right in front of you!
            resetTabletopInFrontOfUser(immediate: false)
        }
    }

    private func resetTabletopInFrontOfUser(immediate: Bool) {
        let targetScale: Float = 0.022
        let tablePos = latestHeadWorldPos + latestHeadForwardXZ * 1.18 + SIMD3<Float>(0, -0.32, 0)
        sceneManager.mixedSpaceTargetScale = targetScale
        sceneManager.immersiveTargetFlyOffset = tablePos
        sceneManager.immersiveTargetYawRadians = atan2(-latestHeadForwardXZ.x, -latestHeadForwardXZ.z)
        sceneManager.isMixedTabletopMode = true
        if immediate {
            sceneManager.mixedSpaceScale = targetScale
            sceneManager.immersiveFlyOffset = tablePos
            sceneManager.immersiveYawRadians = sceneManager.immersiveTargetYawRadians
            sceneManager.immersiveContainer.transform = Transform(
                scale: SIMD3<Float>(repeating: targetScale),
                rotation: simd_quatf(angle: sceneManager.immersiveYawRadians, axis: SIMD3<Float>(0, 1, 0)),
                translation: tablePos
            )
        }
    }

    // MARK: - Head Tracking & Workspace Placement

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
                    if !hasInitializedTablePose {
                        hasInitializedTablePose = true
                        // Enter 1:1 Walk-Inside right away when FullScaleSpace opens (Shared-Space Tabletop is TabletopVolume!)
                        sceneManager.mixedSpaceScale = 1.0
                        sceneManager.mixedSpaceTargetScale = 1.0
                        sceneManager.isMixedTabletopMode = false
                        sceneManager.snapImmersiveToPlayer()
                    }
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
        latestHeadWorldPos = headPos
        latestHeadForwardXZ = fwd
        let yaw = atan2(-fwd.x, -fwd.z)

        // Ergonomic Apple HIG 1.48m reading distance right in front of the user's natural line of sight
        let targetPos = headPos + fwd * 1.48 + SIMD3<Float>(0, -0.05, 0)
        let targetRot = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        windowRig.animateWorkspace(toPosition: targetPos, orientation: targetRot, immediate: immediate)
        windowRig.updateLazyFollowStatusBar(headPos: headPos, headForwardXZ: fwd, headYaw: yaw, force: immediate)
        return true
    }

    private func applySkyAndSun(force: Bool) {
        let ticks = sceneManager.effectiveTimeTicks
        let bucket = Int(round(ticks / 1500.0)) % 16
        let weather = sceneManager.effectiveWeather
        let fxOn = sceneManager.weatherFxEnabled
        let shadows = sceneManager.immersiveShadowsEnabled
        let passthrough = sceneManager.usePassthrough
        let dim = sceneManager.currentDimension

        // Always keep directional sun arc smoothly synced (including storm lightning flashes)
        if let sun = sunLight {
            let l = sceneManager.computeSunLighting(distance: 24.0)
            sun.light.intensity = l.intensity
            sun.light.color = l.color
            sun.look(at: .zero, from: l.pos, relativeTo: nil)
            fillLight?.light.intensity = l.fillIntensity
            fillLight?.light.color = l.fillColor
            if force || lastAppliedShadows != shadows {
                sun.shadow = shadows ? DirectionalLightComponent.Shadow(maximumDistance: 36.0, depthBias: 0.35) : nil
            }
        }

        // Only update Sky Dome texture or Weather ParticleEmitter when quantized bucket / weather / dim changes!
        if force || lastAppliedPassthrough != passthrough || lastAppliedTimeBucket != bucket
            || lastAppliedWeather != weather || lastAppliedDim != dim {
            skyDome?.isEnabled = !passthrough
            if let dome = skyDome,
               let tex = SkyDomeBuilder.makeSkyTexture(forTicks: ticks, weather: weather, dimension: dim) {
                var mat = UnlitMaterial(color: .white)
                mat.faceCulling = .none
                mat.color = .init(texture: .init(tex))
                dome.model?.materials = [mat]
            }
        }
        if force || lastAppliedWeather != weather || lastAppliedWeatherFx != fxOn || lastAppliedDim != dim {
            let activeW: WeatherKind = (fxOn && dim == 0) ? weather : .clear
            SkyDomeBuilder.configureWeatherEmitter(on: weatherEmitterRoot, weather: activeW, isTabletop: false)
        }

        lastAppliedTimeBucket = bucket
        lastAppliedWeather = weather
        lastAppliedWeatherFx = fxOn
        lastAppliedShadows = shadows
        lastAppliedPassthrough = passthrough
        lastAppliedDim = dim
    }
}

/// Option 1 Apple HIG Auto-Facing Front Edge Pill:
/// Frosted Liquid Glass capsule positioned at the front rim of the floating GTNH base (never under feet),
/// offering 1-tap `1:1` dive-inside and `Reset` actions alongside its slim bottom drag handle.
private struct TabletopFrontEdgePillView: View {
    let onEnterFullScale: () -> Void
    let onResetTable: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "circle.grid.3x3.fill")
                    .font(.caption.bold())
                    .foregroundStyle(Color.cyan)
                Text("Tabletop")
                    .font(.caption.bold())
                    .foregroundStyle(Color.white.opacity(0.92))
            }
            .padding(.leading, 6)

            Divider()
                .frame(height: 22)
                .overlay(Color.white.opacity(0.22))

            Button(action: onEnterFullScale) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.bold())
                    Text("1:1")
                        .font(.subheadline.bold())
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(Color.cyan)
            .hoverEffect(.highlight)
            .help("Expand smoothly to 1:1 walk-inside scale")

            Button(action: onResetTable) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.callout.bold())
                    .foregroundStyle(Color.white)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .hoverEffect(.highlight)
            .help("Reset Tabletop in front of you")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.28))
        .clipShape(Capsule())
        .overlay(
            Capsule().strokeBorder(Color.cyan.opacity(0.45), lineWidth: 1.2)
        )
        .glassBackgroundEffect(in: Capsule())
    }
}
