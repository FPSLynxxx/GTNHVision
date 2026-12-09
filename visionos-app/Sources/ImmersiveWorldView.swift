import SwiftUI
import RealityKit
import ARKit
import QuartzCore
import UIKit
import simd

/// Non-ObservableObject per-frame state container so 90 Hz head-tracking, gesture tracking,
/// and dirty-flag caches NEVER invalidate `ImmersiveWorldView.body` or trigger SwiftUI state-in-update UB!
@MainActor
private final class ImmersiveRenderState {
    let instanceId = UUID()
    var activeWindowDragId: String? = nil
    var activeWindowResizeId: String? = nil
    var windowDragStartInWorkspace: SIMD3<Float>? = nil
    var isDraggingDockWorkspace: Bool = false
    var isIgnoringChromeDrag: Bool = false
    var dockDragStartWorkspacePos: SIMD3<Float>? = nil
    var dockDragStartSceneLoc: SIMD3<Float>? = nil
    var isDraggingFrontPill: Bool = false
    var frontPillRoot = Entity()
    var frontPillGrabEntity: ModelEntity? = nil
    var gestureTarget = Entity()
    var lastDragTranslation: SIMD3<Float>? = nil
    var usedTwoHandDuringDrag: Bool = false
    var isRotatingWorld: Bool = false
    var lastRotateAngle: Float? = nil
    var isMagnifyingWorld: Bool = false
    var lastMagnification: Float? = nil
    var magnifyPivotWorld: SIMD3<Float> = SIMD3<Float>(0, 1.15, -1.15)
    var reduceMotion: Bool = false
    var lastAppliedMixedTabletopMode: Bool? = nil
    var frameSub: EventSubscription? = nil
    var skyDome: ModelEntity? = nil
    var skyLoadTask: Task<Void, Never>? = nil
    var weatherEmitterRoot = Entity()
    var sunLight: DirectionalLight? = nil
    var fillLight: DirectionalLight? = nil
    var lastAppliedTimeBucket: Int = -1
    var lastAppliedWeather: WeatherKind? = nil
    var lastAppliedWeatherFx: Bool? = nil
    var lastAppliedShadows: Bool? = nil
    var lastAppliedPassthrough: Bool? = nil
    var lastAppliedDim: Int32? = nil
    var lastAppliedStockShaderReady: Bool = false
    var lastAppliedSunPos: SIMD3<Float>? = nil
    var hasInitializedPose: Bool = false
    var latestHeadWorldPos: SIMD3<Float> = SIMD3<Float>(0, 1.45, 0)
    var latestHeadForwardXZ: SIMD3<Float> = SIMD3<Float>(0, 0, -1)
    var arSession = ARKitSession()
    var worldTracking = WorldTrackingProvider()
    var headAnchorTask: Task<Void, Never>? = nil
    var sunUpdateAccum: Float = 1.0
}

/// Unified Unbounded Mixed-Reality Tabletop + 1:1 Walk-Inside Space (Apple visionOS HIG):
/// - Zero volumetric bounding-box culling: scale seamlessly from `0.005x` miniature tabletop to `1.0x` walk-inside!
/// - Option 1 Auto-Facing Front Edge Pill: hovers cleanly at the front rim facing your head (never under your feet)
///   and auto-hides whenever you zoom in or step inside the base footprint.
/// - Live `.mixed` Passthrough <-> `.progressive` Minecraft Sky Dome toggle.
struct ImmersiveWorldView: View {
    @Binding var immersionStyle: ImmersionStyle
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var wm: WMStore
    @EnvironmentObject private var dashboardStore: CustomDashboardStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let frontPillAttachmentId = "TabletopFrontPill"
    private static let frontPillGrabName = "TabletopFrontPillGrab"

    @State private var windowRig = WMRig()
    @State private var rs = ImmersiveRenderState()

    var body: some View {
        RealityView { content, attachments in
            rs.reduceMotion = reduceMotion
            // 1. 360-degree Procedural Sky Dome (defaults ON for Skybox + native visionOS topmost Companion compositing!)
            // NOTE: NEVER attach ModelSortGroup(.planarUIAlwaysBehind) to world/sky meshes — it disables hardware Early-Z!
            let dome = SkyDomeBuilder.makeSkyDomeEntity()
            dome.isEnabled = !sceneManager.usePassthrough
            content.add(dome)
            rs.skyDome = dome

            // 1b. Lightweight 90 fps RealityKit Weather FX emitter (Rain / Storm / Snow)
            rs.weatherEmitterRoot.name = "ImmersiveWeatherFX"
            rs.weatherEmitterRoot.position = SIMD3<Float>(0, 7.2, 0)
            rs.weatherEmitterRoot.removeFromParent()
            content.add(rs.weatherEmitterRoot)

            // 2. Unbounded world container — initialize immediately at 1.0x walk-inside scale (no miniature flash!)
            let container = sceneManager.immersiveContainer
            if !rs.hasInitializedPose {
                rs.hasInitializedPose = true
                sceneManager.mixedSpaceScale = 1.0
                sceneManager.mixedSpaceTargetScale = 1.0
                sceneManager.snapImmersiveToPlayer()
                sceneManager.immersiveFlyOffset = sceneManager.immersiveTargetFlyOffset
                sceneManager.immersiveYawRadians = sceneManager.immersiveTargetYawRadians
                rs.lastAppliedMixedTabletopMode = false
                Task { @MainActor in
                    sceneManager.isMixedTabletopMode = false
                }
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
            rs.frontPillRoot.name = "TabletopFrontPillRoot"
            rs.frontPillRoot.isEnabled = false
            rs.frontPillRoot.removeFromParent()
            content.add(rs.frontPillRoot)
            mountFrontPill(attachments: attachments)

            // 2b. Invisible 360-degree hollow collision cage so grab-and-pull works smoothly in every direction
            rs.gestureTarget.name = "ImmersiveGestureTarget"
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
            rs.gestureTarget.components.set(InputTargetComponent())
            rs.gestureTarget.components.set(Spatial3DDragTargetComponent())
            rs.gestureTarget.components.set(Spatial3DWorldTargetComponent())
            rs.gestureTarget.components.set(CollisionComponent(shapes: walls))
            content.add(rs.gestureTarget)

            // 2c. Mount SpatialWM workspace at Apple HIG comfortable 1.48m reading distance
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
                store: wm,
                attachments: attachments,
                sceneManager: sceneManager,
                isImmersive: true,
                orbitHandlePosition: SIMD3<Float>(0, -0.42, 0.04),
                force: true
            )

            let sun = DirectionalLight()
            sun.name = "ImmersiveSun"
            content.add(sun)
            rs.sunLight = sun

            let fill = DirectionalLight()
            fill.name = "ImmersiveFillLight"
            fill.look(at: .zero, from: SIMD3<Float>(-16, 12, -14), relativeTo: nil)
            content.add(fill)
            rs.fillLight = fill
            applySkyAndSun(force: true)

            rs.frameSub = content.subscribe(to: SceneEvents.Update.self) { event in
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
                var yawDiff = sceneManager.immersiveTargetYawRadians - sceneManager.immersiveYawRadians
                while yawDiff > .pi { yawDiff -= 2 * .pi }
                while yawDiff < -.pi { yawDiff += 2 * .pi }
                if abs(yawDiff) > 0.0005 {
                    sceneManager.immersiveYawRadians += yawDiff * moveAlpha
                    transformDirty = true
                }
                let scaleDiff = sceneManager.mixedSpaceTargetScale - sceneManager.mixedSpaceScale
                if abs(scaleDiff) > 0.0002 {
                    sceneManager.mixedSpaceScale += scaleDiff * moveAlpha
                    transformDirty = true
                    let nowTabletop = sceneManager.mixedSpaceScale < SceneManager.mixedTabletopScaleThreshold
                    if rs.lastAppliedMixedTabletopMode != nowTabletop {
                        rs.lastAppliedMixedTabletopMode = nowTabletop
                        Task { @MainActor in
                            if sceneManager.isMixedTabletopMode != nowTabletop {
                                sceneManager.isMixedTabletopMode = nowTabletop
                            }
                        }
                    }
                }
                if transformDirty {
                    sceneManager.immersiveContainer.transform = Transform(
                        scale: SIMD3<Float>(repeating: sceneManager.mixedSpaceScale),
                        rotation: simd_quatf(angle: sceneManager.immersiveYawRadians, axis: SIMD3<Float>(0, 1, 0)),
                        translation: sceneManager.immersiveFlyOffset
                    )
                }

                // 2. Query head pose into non-ObservableObject RenderState (ZERO 90 Hz SwiftUI invalidation!)
                var headWorldPos: SIMD3<Float>? = nil
                if rs.worldTracking.state == .running,
                   let anchor = rs.worldTracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()) {
                    let m = anchor.originFromAnchorTransform
                    let hPos = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
                    headWorldPos = hPos
                    rs.latestHeadWorldPos = hPos
                    sceneManager.latestHeadWorldPos = hPos
                    let rawFwd = SIMD3<Float>(-m.columns.2.x, 0, -m.columns.2.z)
                    if simd_length(rawFwd) > 0.001 {
                        let fwd = simd_normalize(rawFwd)
                        rs.latestHeadForwardXZ = fwd
                        let hYaw = atan2(-fwd.x, -fwd.z)
                        sceneManager.latestHeadYawRadians = hYaw
                        if wm.hasStatusBarWindows {
                            windowRig.updateLazyFollowStatusBar(headPos: hPos, headForwardXZ: fwd, headYaw: hYaw)
                        }
                    }
                    // 3D Head-Pose FoV Frustum Culling: disables near subchunks & 2×2 DH buckets strictly behind/outside FoV!
                    sceneManager.updateFovCulling(
                        headPos: hPos,
                        headForward3D: SIMD3<Float>(-m.columns.2.x, -m.columns.2.y, -m.columns.2.z),
                        headRight3D: SIMD3<Float>(m.columns.0.x, m.columns.0.y, m.columns.0.z),
                        headUp3D: SIMD3<Float>(m.columns.1.x, m.columns.1.y, m.columns.1.z)
                    )
                    // Keep weather emitter & 1500m sky dome centered smoothly on the user's head
                    if rs.weatherEmitterRoot.isEnabled {
                        rs.weatherEmitterRoot.position = SIMD3<Float>(hPos.x, hPos.y + 5.8, hPos.z)
                    }
                    if let dome = rs.skyDome, dome.isEnabled {
                        dome.position = hPos
                    }
                }

                // 3. Position Option 1 Auto-Facing Front Edge Pill (O(1) cached bounds; instant early-return at 1:1!)
                updateAutoFacingFrontPill(headPos: headWorldPos ?? rs.latestHeadWorldPos)

                // 4. Step auto-sleeping window springs, world beacon animations & 90 fps storm lightning pulse
                windowRig.stepAnimations(
                    dt: dt,
                    store: wm,
                    isImmersive: true,
                    headWorldPos: headWorldPos,
                    worldOffset: sceneManager.immersiveFlyOffset,
                    sceneManager: sceneManager,
                    reduceMotion: rs.reduceMotion
                )
                sceneManager.stepWorldAnimations(dt: dt)

                rs.sunUpdateAccum += dt
                let isStorm = sceneManager.effectiveWeather == .storm && sceneManager.weatherFxEnabled
                if isStorm || rs.sunUpdateAccum >= 0.50 {
                    rs.sunUpdateAccum = 0
                    applySkyAndSun(force: false)
                    sceneManager.updateDhFogCenter(rs.latestHeadWorldPos)
                }

                bridge.profiler.recordFrame(
                    deltaTime: event.deltaTime,
                    activeMeshes: sceneManager.activeEntitiesCount,
                    activeTriangles: sceneManager.activeTriangles,
                    pendingMeshes: sceneManager.pendingMeshCount,
                    isImmersive: !sceneManager.isMixedTabletopMode,
                    xrayFilter: sceneManager.cachedXrayPipelineTag,
                    maxY: (sceneManager.maxSubchunkY + 1) * 16
                )
            }
        } update: { _, attachments in
            rs.reduceMotion = reduceMotion
            mountFrontPill(attachments: attachments)
            windowRig.sync(
                store: wm,
                attachments: attachments,
                sceneManager: sceneManager,
                isImmersive: true,
                orbitHandlePosition: SIMD3<Float>(0, -0.42, 0.04)
            )
            applySkyAndSun(force: false)
        } attachments: {
            Attachment(id: Self.frontPillAttachmentId) {
                TabletopFrontEdgePillView(
                    onEnterFullScale: { toggleTabletopAndFullScale() },
                    onResetTable: { resetTabletopInFrontOfUser(immediate: false) }
                )
            }
            Attachment(id: WMRig.escapePillAttachmentId) {
                WMImmersiveEscapePillView(wm: wm)
                    .environmentObject(sceneManager)
            }
            ForEach(wm.visibleWindows) { win in
                Attachment(id: win.id) {
                    WMSpawnedWindowView(window: win)
                        .environmentObject(bridge)
                        .environmentObject(sceneManager)
                        .environmentObject(bridge.profiler)
                        .environmentObject(wm)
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
        .onChange(of: sceneManager.isMixedTabletopMode) { _, _ in
            if sceneManager.isImmersiveOpen && bridge.isConnected {
                bridge.sendActiveCameraFocus()
            }
        }
        .onAppear {
            sceneManager.activeImmersiveId = rs.instanceId
            sceneManager.isImmersiveOpen = true
            rs.lastAppliedMixedTabletopMode = false
            sceneManager.isMixedTabletopMode = false
            immersionStyle = sceneManager.usePassthrough
                ? .mixed
                : .progressive(0.0...1.0, initialAmount: 1.0)
            wm.setActiveMode(.immersive)
            wm.onPrimaryWindowClosed = { kind in
                if kind == .waila {
                    bridge.dismissInspector()
                }
            }
            wm.onSummonControlHub = {
                guard !sceneManager.isControlHubOpenRequested else { return }
                let wasOpen = sceneManager.isCompanionWindowOpen
                sceneManager.markControlHubOpenRequested()
                if wasOpen {
                    // Release singleton claim BEFORE dismissing so the reopened ControlHub is never auto-dismissed
                    // while the previous instance finishes its ~250ms visionOS close animation!
                    sceneManager.prepareControlHubReopen()
                    dismissWindow(id: "ControlHub")
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        openWindow(id: "ControlHub")
                    }
                } else {
                    openWindow(id: "ControlHub")
                }
            }
            wm.onExitImmersiveToTabletop = {
                guard !sceneManager.isTransitioningSpace else { return }
                sceneManager.isTransitioningSpace = true
                Task { @MainActor in
                    defer { sceneManager.isTransitioningSpace = false }
                    sceneManager.isIntentionalImmersiveDismiss = true
                    if !sceneManager.isTabletopOpen && !sceneManager.isTabletopOpenRequested {
                        sceneManager.markTabletopOpenRequested()
                        openWindow(id: "TabletopVolume")
                    }
                    await dismissImmersiveSpace()
                }
            }
            HeadsetE2EDriver.shared.registerImmersiveActions(
                openWindow: { id in openWindow(id: id) },
                dismissImmersive: { await dismissImmersiveSpace() }
            )
            bridge.onInspectResult = { result in
                wm.applyLiveWailaUpdate(result)
                dashboardStore.recordBlockInspect(result)
            }
            bridge.onTelemetryTick = { tick in
                if let dim = tick.dim {
                    dashboardStore.syncObservedDimension(dim)
                }
                let hasVisibleDash = wm.visibleWindows.contains { $0.kind == .dashboards }
                let hasOpenDash = hasVisibleDash
                    || sceneManager.isCompanionWindowOpen
                    || dashboardStore.hasActiveAlertBeaconRules
                if hasOpenDash {
                    dashboardStore.recordTelemetry(tick, alertCount: sceneManager.alertBeacons.count)
                    let assigned = dashboardStore.allAssignedBlockCoordsForPoll(currentDim: sceneManager.currentDimension)
                    if !assigned.isEmpty {
                        bridge.sendWidgetPoll(coords: assigned)
                    }
                    if hasVisibleDash {
                        dashboardStore.pollNextWailaThumbnail(using: bridge, currentDim: sceneManager.currentDimension)
                    }
                }
                wm.pollNextLiveWaila(using: bridge, currentDim: sceneManager.currentDimension)
            }
            bridge.onWidgetPollResult = { metrics in
                dashboardStore.recordPolledBlockMetrics(metrics)
                sceneManager.updateWidgetAlertBeacons(dashboardStore.triggeredWidgetBeacons)
            }
            dashboardStore.onBeaconsChanged = { beacons in
                sceneManager.updateWidgetAlertBeacons(beacons)
            }
            bridge.onSelfTestRequested = {
                OnDeviceSelfTest.run(
                    bridge: bridge,
                    sceneManager: sceneManager,
                    wm: wm,
                    dashboardStore: dashboardStore
                )
            }
            bridge.onValidateResult = { result in
                wm.applyLiveWailaUpdate(result)
                dashboardStore.recordWailaThumbnailRefresh(result)
            }
            bridge.onConnected = {
                wm.validateLockedWindows(using: bridge, currentDim: sceneManager.currentDimension)
                bridge.sendActiveCameraFocus()
            }
            if bridge.isConnected {
                wm.validateLockedWindows(using: bridge, currentDim: sceneManager.currentDimension)
                bridge.sendActiveCameraFocus()
            } else {
                bridge.connectIfIdle()
            }
            wm.onRecenterWorkspace = {
                wm.resetWorkspaceAnchor(for: .immersive)
                recenterWorkspaceToHead(immediate: false, useDefaultOffset: true)
            }
            wm.onWorkspaceAnchorChanged = { mode, _ in
                guard mode == .immersive else { return }
                recenterWorkspaceToHead(immediate: false, useDefaultOffset: false)
            }
            sceneManager.onToggleTabletopFullScale = {
                toggleTabletopAndFullScale()
            }
            sceneManager.onResetMixedTabletop = {
                resetTabletopInFrontOfUser(immediate: false)
            }
            startHeadTrackingAndCenterWorkspace()
        }
        // Quick gaze + pinch: VR Tap-to-Inspect any Minecraft block (scoped strictly to 3D world chunks & cage so UI attachment buttons never compete!)
        .simultaneousGesture(
            SpatialTapGesture()
                .targetedToEntity(where: .has(Spatial3DWorldTargetComponent.self))
                .onEnded { value in
                    if isReservedChromeOrPill(value.entity) { return }
                    if value.entity.name == "ImmersiveGestureTarget" {
                        if let w = wm.primaryWindow(kind: .waila),
                           w.isVisibleInSpace && !wm.areAllHidden && w.presentation == .floating {
                            wm.close(.waila)
                        }
                        return
                    }
                    let localPt = value.convert(value.location3D, from: .local, to: sceneManager.worldRoot)
                    let worldPt = sceneManager.worldCoordinates(
                        forWorldRootLocalPoint: SIMD3<Float>(Float(localPt.x), Float(localPt.y), Float(localPt.z))
                    )
                    bridge.sendInspectRequest(fx: worldPt.x, fy: worldPt.y, fz: worldPt.z, dim: sceneManager.currentDimension)
                    _ = wm.open(.waila)
                }
        )
        // 1-hand pinch & drag: scoped to 3D handles, front pill grab & world chunks so SwiftUI attachment buttons (`X`, `-`, `...`) receive uncontested clicks
        .simultaneousGesture(
            DragGesture()
                .targetedToEntity(where: .has(Spatial3DDragTargetComponent.self))
                .onChanged { value in
                    if rs.activeWindowDragId == nil
                        && rs.activeWindowResizeId == nil
                        && !rs.isDraggingDockWorkspace
                        && !rs.isDraggingFrontPill
                        && !rs.isIgnoringChromeDrag
                        && rs.lastDragTranslation == nil {
                        rs.usedTwoHandDuringDrag = false
                        if WMRig.isOrbitHandle(value.entity) {
                            rs.isDraggingDockWorkspace = true
                            rs.dockDragStartWorkspacePos = windowRig.workspaceRoot.position
                            let loc = value.convert(value.location3D, from: .local, to: .scene)
                            rs.dockDragStartSceneLoc = SIMD3<Float>(Float(loc.x), Float(loc.y), Float(loc.z))
                            windowRig.isOrbitingWorkspace = true
                        } else if let winId = WMRig.grabWindowId(from: value.entity) {
                            rs.activeWindowDragId = winId
                            let loc = value.convert(value.location3D, from: .local, to: windowRig.workspaceRoot)
                            rs.windowDragStartInWorkspace = SIMD3<Float>(Float(loc.x), Float(loc.y), Float(loc.z))
                            wm.beginDrag(id: winId)
                        } else if let target = WMRig.resizeTarget(from: value.entity) {
                            rs.activeWindowResizeId = target.id
                            let loc = value.convert(value.location3D, from: .local, to: windowRig.workspaceRoot)
                            rs.windowDragStartInWorkspace = SIMD3<Float>(Float(loc.x), Float(loc.y), Float(loc.z))
                            wm.beginResize(id: target.id, corner: target.corner)
                        } else if value.entity.name == Self.frontPillGrabName {
                            rs.isDraggingFrontPill = true
                            let d0 = value.convert(value.translation3D, from: .local, to: .scene)
                            rs.lastDragTranslation = SIMD3<Float>(Float(d0.x), Float(d0.y), Float(d0.z))
                        } else if WMRig.isChromeEntity(value.entity) || isFrontPillEntity(value.entity) {
                            rs.isIgnoringChromeDrag = true
                        } else if !rs.isRotatingWorld && !rs.isMagnifyingWorld {
                            let d0 = value.convert(value.translation3D, from: .local, to: .scene)
                            rs.lastDragTranslation = SIMD3<Float>(Float(d0.x), Float(d0.y), Float(d0.z))
                        } else {
                            rs.usedTwoHandDuringDrag = true
                        }
                    }

                    if rs.isIgnoringChromeDrag {
                        // Ignore drags initiated on SwiftUI window attachments / front pill buttons so scrolling or sliders never fly the world
                    } else if rs.isDraggingDockWorkspace, let startWs = rs.dockDragStartWorkspacePos, let startLoc = rs.dockDragStartSceneLoc {
                        let cur = value.convert(value.location3D, from: .local, to: .scene)
                        let d = SIMD3<Float>(Float(cur.x), Float(cur.y), Float(cur.z)) - startLoc
                        let proposed = startWs + d
                        windowRig.orbitWorkspace(around: rs.latestHeadWorldPos, to: proposed)
                    } else if let winId = rs.activeWindowDragId, let startLoc = rs.windowDragStartInWorkspace {
                        let cur = value.convert(value.location3D, from: .local, to: windowRig.workspaceRoot)
                        let d = SIMD3<Float>(Float(cur.x), Float(cur.y), Float(cur.z)) - startLoc
                        wm.updateDrag(id: winId, deltaWorkspace: d)
                        windowRig.applyLiveTransforms(store: wm)
                    } else if let winId = rs.activeWindowResizeId, let startLoc = rs.windowDragStartInWorkspace {
                        let cur = value.convert(value.location3D, from: .local, to: windowRig.workspaceRoot)
                        let d = SIMD3<Float>(Float(cur.x), Float(cur.y), Float(cur.z)) - startLoc
                        wm.updateResize(id: winId, deltaWorkspace: d)
                        windowRig.applyLiveTransforms(store: wm)
                    } else if rs.isDraggingFrontPill {
                        let d = value.convert(value.translation3D, from: .local, to: .scene)
                        let cur = SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                        let prev = rs.lastDragTranslation ?? cur
                        rs.lastDragTranslation = cur
                        sceneManager.immersiveTargetFlyOffset += (cur - prev)
                    } else if !rs.isRotatingWorld && !rs.isMagnifyingWorld {
                        let d = value.convert(value.translation3D, from: .local, to: .scene)
                        let cur = SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                        let prev = rs.lastDragTranslation ?? cur
                        let step = cur - prev
                        rs.lastDragTranslation = cur
                        if sceneManager.mixedSpaceScale < SceneManager.mixedTabletopScaleThreshold {
                            sceneManager.immersiveTargetFlyOffset += step * 1.15
                        } else {
                            sceneManager.immersiveTargetFlyOffset += SIMD3<Float>(step.x * 4.0, step.y * 2.6, step.z * 4.0)
                        }
                    } else {
                        rs.usedTwoHandDuringDrag = true
                        // Sync baseline while 2-hand gesture active so lifting 1 hand NEVER causes a jump!
                        let d = value.convert(value.translation3D, from: .local, to: .scene)
                        rs.lastDragTranslation = SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                    }
                }
                .onEnded { value in
                    if rs.isIgnoringChromeDrag {
                        rs.isIgnoringChromeDrag = false
                    } else if rs.isDraggingDockWorkspace {
                        rs.isDraggingDockWorkspace = false
                        rs.dockDragStartWorkspacePos = nil
                        rs.dockDragStartSceneLoc = nil
                        windowRig.isOrbitingWorkspace = false
                        saveImmersiveWorkspaceAnchorFromCurrentPose()
                    } else if let winId = rs.activeWindowDragId {
                        wm.endDrag(id: winId)
                        rs.activeWindowDragId = nil
                        rs.windowDragStartInWorkspace = nil
                    } else if let winId = rs.activeWindowResizeId {
                        wm.endResize(id: winId)
                        rs.activeWindowResizeId = nil
                        rs.windowDragStartInWorkspace = nil
                    } else if rs.isDraggingFrontPill {
                        rs.isDraggingFrontPill = false
                    } else if !rs.isRotatingWorld
                        && !rs.isMagnifyingWorld
                        && !rs.usedTwoHandDuringDrag
                        && !rs.isIgnoringChromeDrag,
                        rs.lastDragTranslation != nil,
                        sceneManager.mixedSpaceScale >= SceneManager.mixedTabletopScaleThreshold {
                        // Gentle comfort coast ONLY in full 1:1 walk-inside locomotion
                        let pred = value.convert(value.predictedEndTranslation3D, from: .local, to: .scene)
                        let cur = value.convert(value.translation3D, from: .local, to: .scene)
                        let extra = SIMD3<Float>(Float(pred.x - cur.x), Float(pred.y - cur.y), Float(pred.z - cur.z))
                        let clampedCoast = simd_clamp(extra * 1.3, SIMD3<Float>(repeating: -1.6), SIMD3<Float>(repeating: 1.6))
                        sceneManager.immersiveTargetFlyOffset += clampedCoast
                    }
                    rs.isIgnoringChromeDrag = false
                    rs.usedTwoHandDuringDrag = false
                    rs.lastDragTranslation = nil
                }
        )
        // 2-hand magnify: incremental ratio scaling around front focal pivot (composes cleanly with simultaneous rotate!)
        .simultaneousGesture(
            MagnifyGesture()
                .targetedToEntity(where: .has(Spatial3DWorldTargetComponent.self))
                .onChanged { value in
                    if isReservedChromeOrPill(value.entity) { return }
                    if rs.activeWindowDragId != nil || rs.activeWindowResizeId != nil || rs.isDraggingDockWorkspace || rs.isDraggingFrontPill { return }
                    rs.isMagnifyingWorld = true
                    if rs.lastDragTranslation != nil { rs.usedTwoHandDuringDrag = true }
                    let curMag = max(Float(value.magnification), 0.05)
                    if rs.lastMagnification == nil {
                        rs.lastMagnification = curMag
                        rs.magnifyPivotWorld = rs.latestHeadWorldPos + rs.latestHeadForwardXZ * 0.85 + SIMD3<Float>(0, -0.18, 0)
                        return
                    }
                    let prevMag = rs.lastMagnification ?? curMag
                    rs.lastMagnification = curMag
                    let stepRatio = curMag / max(prevMag, 0.05)
                    let prevScale = sceneManager.mixedSpaceTargetScale
                    let nextScale = min(max(prevScale * stepRatio, 0.005), 1.0)
                    let appliedRatio = nextScale / max(prevScale, 0.0001)
                    sceneManager.mixedSpaceTargetScale = nextScale
                    sceneManager.immersiveTargetFlyOffset = rs.magnifyPivotWorld + (sceneManager.immersiveTargetFlyOffset - rs.magnifyPivotWorld) * appliedRatio
                }
                .onEnded { _ in
                    rs.isMagnifyingWorld = false
                    rs.lastMagnification = nil
                }
        )
        // 2-hand rotate: incremental Y-axis rotation composing cleanly with simultaneous magnify!
        .simultaneousGesture(
            RotateGesture3D(constrainedToAxis: .y)
                .targetedToEntity(where: .has(Spatial3DWorldTargetComponent.self))
                .onChanged { value in
                    if isReservedChromeOrPill(value.entity) { return }
                    if rs.activeWindowDragId != nil || rs.activeWindowResizeId != nil || rs.isDraggingDockWorkspace || rs.isDraggingFrontPill { return }
                    rs.isRotatingWorld = true
                    if rs.lastDragTranslation != nil { rs.usedTwoHandDuringDrag = true }
                    let sign: Double = value.rotation.axis.y >= 0 ? 1.0 : -1.0
                    let curAngle = Float(value.rotation.angle.radians * sign)
                    let prevAngle = rs.lastRotateAngle ?? curAngle
                    rs.lastRotateAngle = curAngle
                    var stepYaw = curAngle - prevAngle
                    while stepYaw > .pi { stepYaw -= 2 * .pi }
                    while stepYaw < -.pi { stepYaw += 2 * .pi }
                    guard abs(stepYaw) > 0.00001 else { return }
                    let rotQ = simd_quatf(angle: stepYaw, axis: SIMD3<Float>(0, 1, 0))
                    let curOffset = sceneManager.immersiveTargetFlyOffset
                    let pivot = (sceneManager.mixedSpaceScale < SceneManager.mixedTabletopScaleThreshold) ? curOffset : rs.latestHeadWorldPos
                    sceneManager.immersiveTargetYawRadians += stepYaw
                    sceneManager.immersiveTargetFlyOffset = pivot + rotQ.act(curOffset - pivot)
                }
                .onEnded { _ in
                    rs.isRotatingWorld = false
                    rs.lastRotateAngle = nil
                }
        )
        .onDisappear {
            rs.headAnchorTask?.cancel()
            rs.headAnchorTask = nil
            rs.skyLoadTask?.cancel()
            rs.skyLoadTask = nil
            let sessionToStop = rs.arSession
            Task { sessionToStop.stop() }
            rs.frameSub?.cancel()
            rs.frameSub = nil
            windowRig.teardown()
            rs.frontPillRoot.removeFromParent()
            rs.frontPillGrabEntity = nil
            guard sceneManager.activeImmersiveId == rs.instanceId else { return }
            sceneManager.activeImmersiveId = nil
            sceneManager.immersiveContainer.removeFromParent()
            sceneManager.isImmersiveOpen = false
            if !sceneManager.isTabletopOpen {
                sceneManager.onToggleTabletopFullScale = nil
                sceneManager.onResetMixedTabletop = nil
            }
            if wm.activeMode == .immersive {
                wm.onRecenterWorkspace = nil
                wm.onWorkspaceAnchorChanged = nil
                wm.onExitImmersiveToTabletop = nil
                wm.setActiveMode(.tabletop)
            }
            sceneManager.attachToDiorama()
            bridge.sendActiveCameraFocus()
            // Digital Crown or system exit from FullScaleSpace: reopen Shared-Space TabletopVolume cleanly!
            let wasIntentional = sceneManager.isIntentionalImmersiveDismiss
            sceneManager.isIntentionalImmersiveDismiss = false
            if !wasIntentional && !sceneManager.isTabletopOpen && !sceneManager.isTabletopOpenRequested {
                sceneManager.markTabletopOpenRequested()
                openWindow(id: "TabletopVolume")
            }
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
        WMRig.isChromeEntity(entity) || isFrontPillEntity(entity)
    }

    private func mountFrontPill(attachments: RealityViewAttachments) {
        if let pillAtt = attachments.entity(for: Self.frontPillAttachmentId) {
            if pillAtt.parent !== rs.frontPillRoot {
                rs.frontPillRoot.addChild(pillAtt)
            }
            pillAtt.position = .zero
            pillAtt.isEnabled = true
        }
        if rs.frontPillGrabEntity == nil {
            // Subtle slim Apple HIG grab capsule positioned cleanly directly ABOVE the Behind+Above Bar
            var mat = UnlitMaterial(color: UIColor(red: 0.65, green: 0.90, blue: 1.0, alpha: 1.0))
            mat.blending = .transparent(opacity: .init(scale: 0.48))
            let grab = ModelEntity(
                mesh: .generateBox(size: SIMD3<Float>(0.14, 0.009, 0.009), cornerRadius: 0.0045),
                materials: [mat]
            )
            grab.name = Self.frontPillGrabName
            grab.position = SIMD3<Float>(0, 0.056, 0.0)
            grab.components.set(InputTargetComponent())
            grab.components.set(Spatial3DDragTargetComponent())
            grab.components.set(HoverEffectComponent())
            grab.collision = CollisionComponent(shapes: [.generateBox(size: SIMD3<Float>(0.22, 0.026, 0.024))])
            rs.frontPillRoot.addChild(grab)
            rs.frontPillGrabEntity = grab
        }
    }

    private func updateAutoFacingFrontPill(headPos: SIMD3<Float>) {
        let scale = sceneManager.mixedSpaceScale
        // O(1) early-return in 1:1 walk-inside mode (ZERO entity tree traversal!)
        guard scale < SceneManager.mixedTabletopScaleThreshold else {
            if rs.frontPillRoot.isEnabled { rs.frontPillRoot.isEnabled = false }
            return
        }

        // Transform O(1) cached local chunk bounds (excluding tall alert beacons!) into room space
        let rotY = simd_quatf(angle: sceneManager.immersiveYawRadians, axis: SIMD3<Float>(0, 1, 0))
        let baseCenterWorld: SIMD3<Float>
        let halfLocalX: Float
        let halfLocalZ: Float
        let maxWorldY: Float
        if let localBox = sceneManager.cachedWorldChunkBounds {
            let localCenter = localBox.center
            let worldCenter = sceneManager.immersiveFlyOffset + rotY.act(localCenter * scale)
            baseCenterWorld = worldCenter
            halfLocalX = max(localBox.extents.x * 0.5 * scale, 0.25)
            halfLocalZ = max(localBox.extents.z * 0.5 * scale, 0.25)
            maxWorldY = sceneManager.immersiveFlyOffset.y + localBox.max.y * scale
        } else {
            baseCenterWorld = sceneManager.immersiveFlyOffset
            halfLocalX = 0.28
            halfLocalZ = 0.28
            maxWorldY = sceneManager.immersiveFlyOffset.y + 0.24
        }

        let toHeadXZ = SIMD2<Float>(headPos.x - baseCenterWorld.x, headPos.z - baseCenterWorld.z)
        let distFromBoundsCenter = simd_length(toHeadXZ)
        let dirXZ = distFromBoundsCenter > 0.05 ? (toHeadXZ / distFromBoundsCenter) : SIMD2<Float>(0, 1)

        // Project head direction into container's local XZ axes so rotated AABBs never over-expand by 2x
        let invRot = simd_quatf(angle: -sceneManager.immersiveYawRadians, axis: SIMD3<Float>(0, 1, 0))
        let localDir = invRot.act(SIMD3<Float>(dirXZ.x, 0, dirXZ.y))
        let projectedBoxExtent = abs(localDir.x) * halfLocalX + abs(localDir.z) * halfLocalZ

        let shouldShow = distFromBoundsCenter > (projectedBoxExtent + 0.14)
        rs.frontPillRoot.isEnabled = shouldShow
        guard shouldShow, distFromBoundsCenter > 0.05 else { return }

        // Place BEHIND (opposite side from head) and ABOVE the enlarged Tabletop sphere so it stays
        // completely clear of the model and comfortably gaze-pinch clickable!
        let backDist = min(projectedBoxExtent + 0.18, 1.35)
        let pillX = baseCenterWorld.x - dirXZ.x * backDist
        let pillZ = baseCenterWorld.z - dirXZ.y * backDist
        let preferredY = maxWorldY + 0.14
        let pillY = min(max(preferredY, headPos.y + 0.12), headPos.y + 0.72)

        rs.frontPillRoot.position = SIMD3<Float>(pillX, pillY, pillZ)
        let yaw = atan2(dirXZ.x, dirXZ.y)
        // Gentle downward comfort tilt (~11°) since the bar hovers above eye level
        let tiltDown = simd_quatf(angle: 0.19, axis: SIMD3<Float>(1, 0, 0))
        rs.frontPillRoot.orientation = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0)) * tiltDown
    }

    private func toggleTabletopAndFullScale() {
        if sceneManager.mixedSpaceTargetScale < SceneManager.mixedTabletopScaleThreshold {
            sceneManager.mixedSpaceTargetScale = 1.0
            sceneManager.snapImmersiveToPlayer()
        } else {
            resetTabletopInFrontOfUser(immediate: false)
        }
    }

    private func resetTabletopInFrontOfUser(immediate: Bool) {
        let targetScale: Float = 0.026
        let targetYaw = atan2(-rs.latestHeadForwardXZ.x, -rs.latestHeadForwardXZ.z)
        let rotY = simd_quatf(angle: targetYaw, axis: SIMD3<Float>(0, 1, 0))
        let playerLocal = sceneManager.playerLocalOffsetInWorldRoot
        let desiredCenter = rs.latestHeadWorldPos + rs.latestHeadForwardXZ * 1.18 + SIMD3<Float>(0, -0.26, 0)
        // Offset container so the live Minecraft player sits dead-center in the tabletop sphere!
        let tablePos = desiredCenter - rotY.act(playerLocal * targetScale)
        sceneManager.mixedSpaceTargetScale = targetScale
        sceneManager.immersiveTargetFlyOffset = tablePos
        sceneManager.immersiveTargetYawRadians = targetYaw
        if immediate {
            rs.lastAppliedMixedTabletopMode = true
            sceneManager.isMixedTabletopMode = true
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
        rs.headAnchorTask?.cancel()
        rs.headAnchorTask = Task { @MainActor in
            guard WorldTrackingProvider.isSupported else { return }
            do {
                try await rs.arSession.run([rs.worldTracking])
            } catch {
                return
            }
            for _ in 0..<40 {
                guard !Task.isCancelled else { return }
                if rs.worldTracking.state == .running, recenterWorkspaceToHead(immediate: true) {
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func saveImmersiveWorkspaceAnchorFromCurrentPose() {
        let fwd = simd_length(rs.latestHeadForwardXZ) > 0.001
            ? simd_normalize(rs.latestHeadForwardXZ)
            : SIMD3<Float>(0, 0, -1)
        let right = SIMD3<Float>(-fwd.z, 0, fwd.x)
        let delta = windowRig.workspaceRoot.position - rs.latestHeadWorldPos
        let rightOffset = min(max(simd_dot(delta, right), -1.6), 1.6)
        let upOffset = min(max(delta.y, -0.65), 0.85)
        let fwdDist = min(max(simd_dot(delta, fwd), 0.90), 2.55)
        wm.setWorkspaceAnchor(SIMD3<Float>(rightOffset, upOffset, fwdDist), for: .immersive, recordUndo: true)
    }

    @discardableResult
    private func recenterWorkspaceToHead(immediate: Bool = false, useDefaultOffset: Bool = false) -> Bool {
        guard rs.worldTracking.state == .running,
              let anchor = rs.worldTracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()) else {
            return false
        }
        let m = anchor.originFromAnchorTransform
        let headPos = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        let rawForward = SIMD3<Float>(-m.columns.2.x, 0, -m.columns.2.z)
        guard simd_length(rawForward) > 0.001 else { return false }
        let fwd = simd_normalize(rawForward)
        let right = SIMD3<Float>(-fwd.z, 0, fwd.x)
        rs.latestHeadWorldPos = headPos
        sceneManager.latestHeadWorldPos = headPos
        rs.latestHeadForwardXZ = fwd
        let yaw = atan2(-fwd.x, -fwd.z)

        // Apply Immersive's own saved head-relative `(right, up, forward)` offset (independent of Tabletop!)
        let offset = useDefaultOffset
            ? WMLayoutEngine.defaultImmersiveAnchor
            : wm.workspaceAnchor(for: .immersive)
        let targetPos = headPos + right * offset.x + SIMD3<Float>(0, offset.y, 0) + fwd * offset.z
        let toHead = headPos - targetPos
        let faceYaw = simd_length(SIMD2<Float>(toHead.x, toHead.z)) > 0.05 ? atan2(toHead.x, toHead.z) : yaw
        let targetRot = simd_quatf(angle: faceYaw, axis: SIMD3<Float>(0, 1, 0))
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

        // Keep directional sun arc smoothly synced while skipping redundant per-frame matrix writes at 90 fps!
        if let sun = rs.sunLight {
            let l = sceneManager.computeSunLighting(distance: 24.0)
            let isStorm = weather == .storm && fxOn
            let sunMoved = rs.lastAppliedSunPos.map { simd_distance($0, l.pos) > 0.06 } ?? true
            if force || isStorm || sunMoved || rs.lastAppliedWeather != weather || rs.lastAppliedDim != dim {
                sun.light.intensity = l.intensity
                sun.light.color = l.color
                sun.look(at: .zero, from: l.pos, relativeTo: nil)
                rs.fillLight?.light.intensity = l.fillIntensity
                rs.fillLight?.light.color = l.fillColor
                rs.lastAppliedSunPos = l.pos
            }
            if force || rs.lastAppliedShadows != shadows {
                sun.shadow = shadows ? DirectionalLightComponent.Shadow(maximumDistance: 36.0, depthBias: 0.35) : nil
            }
        }

        // Skip Sky Dome texture generation entirely in Passthrough mode; build asynchronously off-main-thread when Sky Dome is active!
        let shaderReady = sceneManager.isStockShaderReady
        if force || rs.lastAppliedPassthrough != passthrough || rs.lastAppliedTimeBucket != bucket
            || rs.lastAppliedWeather != weather || rs.lastAppliedDim != dim || rs.lastAppliedStockShaderReady != shaderReady {
            rs.skyDome?.isEnabled = !passthrough
            if !passthrough, let dome = rs.skyDome {
                rs.skyLoadTask?.cancel()
                rs.skyLoadTask = Task { @MainActor in
                    guard let tex = await SkyDomeBuilder.makeSkyTextureAsync(forTicks: ticks, weather: weather, dimension: dim),
                          !Task.isCancelled else { return }
                    let mat = sceneManager.makeSkyDomeMaterial(texture: tex)
                    dome.model?.materials = [mat]
                }
            }
        }
        if force || rs.lastAppliedWeather != weather || rs.lastAppliedWeatherFx != fxOn || rs.lastAppliedDim != dim {
            let activeW: WeatherKind = (fxOn && dim == 0) ? weather : .clear
            SkyDomeBuilder.configureWeatherEmitter(on: rs.weatherEmitterRoot, weather: activeW, isTabletop: false)
        }

        rs.lastAppliedTimeBucket = bucket
        rs.lastAppliedWeather = weather
        rs.lastAppliedWeatherFx = fxOn
        rs.lastAppliedShadows = shadows
        rs.lastAppliedPassthrough = passthrough
        rs.lastAppliedDim = dim
        rs.lastAppliedStockShaderReady = shaderReady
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
            .contentShape(.hoverEffect, Capsule())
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
            .contentShape(.hoverEffect, Circle())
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
