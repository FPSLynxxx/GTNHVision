import SwiftUI
import RealityKit
import simd

@MainActor
private final class DioramaRenderState {
    let instanceId = UUID()
    var activeWindowDragId: String? = nil
    var activeWindowResizeId: String? = nil
    var windowDragStartInWorkspace: SIMD3<Float>? = nil
    var isDraggingDockWorkspace: Bool = false
    var isIgnoringChromeDrag: Bool = false
    var dockDragStartWorkspacePos: SIMD3<Float>? = nil
    var dockDragStartSceneLoc: SIMD3<Float>? = nil
    var lastPanTranslation: SIMD3<Float>? = nil
    var isRotating: Bool = false
    var lastRotateAngle: Float? = nil
    var isMagnifying: Bool = false
    var lastMagnification: Float? = nil
    var reduceMotion: Bool = false
    var frameSub: EventSubscription? = nil
    var tabletopSun: DirectionalLight? = nil
    var tabletopFillLight: DirectionalLight? = nil
    var tabletopWeatherRoot = Entity()
    var lastAppliedWeather: WeatherKind? = nil
    var lastAppliedWeatherFx: Bool? = nil
    var lastAppliedShadows: Bool? = nil
    var sunUpdateAccum: Float = 1.0
}

struct DioramaView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var wm: WMStore
    @EnvironmentObject private var dashboardStore: CustomDashboardStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var windowRig = WMRig()
    @State private var rs = DioramaRenderState()

    var body: some View {
        RealityView { content, attachments in
            rs.reduceMotion = reduceMotion
            // Note: WMStore.init already guarantees `.tabletop` mode + open stage before first render; `.onAppear` re-validates after 1:1 transitions!
            sceneManager.attachToDiorama()
            sceneManager.applyDioramaTransform()

            // Mount SpatialWM v2 workspace (owns Option A Floating Holographic Tabletop stage + all docked/floating HUDs!)
            windowRig.workspaceRoot.removeFromParent()
            windowRig.orbitWorkspaceInTabletop(to: wm.workspaceAnchor(for: .tabletop))
            windowRig.workspaceRoot.scale = SIMD3<Float>(repeating: 1.0)
            content.add(windowRig.workspaceRoot)

            windowRig.statusBarRoot.removeFromParent()
            windowRig.statusBarRoot.position = SIMD3<Float>(0, 0.44, 0.10)
            content.add(windowRig.statusBarRoot)

            windowRig.sync(
                store: wm,
                attachments: attachments,
                sceneManager: sceneManager,
                isImmersive: false,
                orbitHandlePosition: SIMD3<Float>(0, -0.36, 0.26),
                force: true
            )

            let sun = DirectionalLight()
            sun.name = "TabletopSun"
            content.add(sun)
            rs.tabletopSun = sun

            // Soft opposite sky/bounce fill light so back-facing sides of machines/chests never crush to black
            let fill = DirectionalLight()
            fill.name = "TabletopFillLight"
            fill.light.intensity = 1050
            fill.light.color = UIColor(red: 0.86, green: 0.91, blue: 1.0, alpha: 1.0)
            fill.look(at: .zero, from: SIMD3<Float>(-0.9, 0.8, -1.0), relativeTo: nil)
            content.add(fill)
            rs.tabletopFillLight = fill
            rs.tabletopWeatherRoot.name = "TabletopWeatherFX"
            rs.tabletopWeatherRoot.position = SIMD3<Float>(0, 0.24, 0.14)
            rs.tabletopWeatherRoot.removeFromParent()
            content.add(rs.tabletopWeatherRoot)
            updateTabletopSun(sun)

            rs.frameSub = content.subscribe(to: SceneEvents.Update.self) { event in
                let dt = Float(min(max(event.deltaTime, 0.001), 0.05))
                sceneManager.stepWorldAnimations(dt: dt)
                let userInteracting = rs.lastPanTranslation != nil || rs.isRotating || rs.isMagnifying
                sceneManager.stepTabletopCompanion(dt: dt, isUserInteracting: userInteracting)
                if let s = rs.tabletopSun {
                    rs.sunUpdateAccum += dt
                    let isStorm = sceneManager.effectiveWeather == .storm && sceneManager.weatherFxEnabled
                    if isStorm || rs.sunUpdateAccum >= 0.50 {
                        rs.sunUpdateAccum = 0
                        updateTabletopSun(s)
                    }
                }
                windowRig.stepAnimations(
                    dt: dt,
                    store: wm,
                    isImmersive: false,
                    headWorldPos: nil,
                    sceneManager: sceneManager,
                    reduceMotion: rs.reduceMotion
                )
                if !sceneManager.isImmersiveOpen {
                    bridge.profiler.recordFrame(
                        deltaTime: event.deltaTime,
                        activeMeshes: sceneManager.activeEntitiesCount,
                        activeTriangles: sceneManager.activeTriangles,
                        pendingMeshes: sceneManager.pendingMeshCount,
                        isImmersive: false,
                        xrayFilter: sceneManager.cachedXrayPipelineTag,
                        maxY: (sceneManager.maxSubchunkY + 1) * 16
                    )
                }
            }
        } update: { _, attachments in
            rs.reduceMotion = reduceMotion
            if !sceneManager.isImmersiveOpen && !sceneManager.isTransitioningSpace
                && sceneManager.worldRoot.parent !== sceneManager.dioramaContainer {
                sceneManager.attachToDiorama()
            }
            if let sun = rs.tabletopSun {
                updateTabletopSun(sun)
            }
            windowRig.sync(
                store: wm,
                attachments: attachments,
                sceneManager: sceneManager,
                isImmersive: false,
                orbitHandlePosition: SIMD3<Float>(0, -0.36, 0.26)
            )
        } attachments: {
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
        .onAppear {
            sceneManager.activeDioramaId = rs.instanceId
            sceneManager.isTabletopOpen = true
            sceneManager.isMixedTabletopMode = true
            sceneManager.dioramaContainer.isEnabled = true
            wm.ensureTabletopStageActive()
            sceneManager.attachToDiorama()
            sceneManager.applyDioramaTransform()
            sceneManager.onToggleTabletopFullScale = nil
            sceneManager.onResetMixedTabletop = {
                sceneManager.resetDioramaView()
            }
            wm.onRecenterWorkspace = {
                wm.resetWorkspaceAnchor(for: .tabletop)
            }
            wm.onWorkspaceAnchorChanged = { mode, anchor in
                guard mode == .tabletop else { return }
                windowRig.orbitWorkspaceInTabletop(to: anchor)
            }
            wm.onPrimaryWindowClosed = { kind in
                if kind == .waila {
                    bridge.dismissInspector()
                }
            }
            wm.onSummonControlHub = {
                if !sceneManager.isCompanionWindowOpen && !sceneManager.isControlHubOpenRequested {
                    sceneManager.markControlHubOpenRequested()
                    openWindow(id: "ControlHub")
                }
            }
            wm.onEnterImmersiveFromTabletop = {
                enterFullScaleSpace()
            }
            HeadsetE2EDriver.shared.registerDioramaActions(
                openWindow: { id in openWindow(id: id) },
                dismissWindow: { id in dismissWindow(id: id) },
                openImmersive: { id in await openImmersiveSpace(id: id) }
            )
            HeadsetE2EDriver.shared.startIfEnabled(
                bridge: bridge,
                sceneManager: sceneManager,
                wm: wm,
                dashboardStore: dashboardStore
            )
            if !sceneManager.isCompanionWindowOpen && !sceneManager.isControlHubOpenRequested {
                sceneManager.markControlHubOpenRequested()
                openWindow(id: "ControlHub")
            }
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
                if !sceneManager.isImmersiveOpen {
                    sceneManager.centerDioramaOnPlayer(preserveScaleAndYaw: true)
                }
            }
            if bridge.isConnected {
                wm.validateLockedWindows(using: bridge, currentDim: sceneManager.currentDimension)
                bridge.sendActiveCameraFocus()
                sceneManager.centerDioramaOnPlayer(preserveScaleAndYaw: true)
            } else {
                bridge.connectIfIdle()
            }
        }
        .onDisappear {
            rs.frameSub?.cancel()
            rs.frameSub = nil
            windowRig.teardown()
            guard sceneManager.activeDioramaId == rs.instanceId else { return }
            sceneManager.activeDioramaId = nil
            sceneManager.dioramaContainer.removeFromParent()
            sceneManager.isTabletopOpen = false
            if wm.activeMode == .tabletop {
                wm.onRecenterWorkspace = nil
                wm.onWorkspaceAnchorChanged = nil
                wm.onEnterImmersiveFromTabletop = nil
            }
        }
        // Quick gaze + pinch: VR Tap-to-Inspect any block on the tabletop (scoped strictly to 3D world chunks so UI attachment buttons never compete!)
        .simultaneousGesture(
            SpatialTapGesture()
                .targetedToEntity(where: .has(Spatial3DWorldTargetComponent.self))
                .onEnded { value in
                    if WMRig.isChromeEntity(value.entity) { return }
                    if sceneManager.companionViewLocked { return }
                    let localPt = value.convert(value.location3D, from: .local, to: sceneManager.worldRoot)
                    let worldPt = sceneManager.worldCoordinates(
                        forWorldRootLocalPoint: SIMD3<Float>(Float(localPt.x), Float(localPt.y), Float(localPt.z))
                    )
                    bridge.sendInspectRequest(fx: worldPt.x, fy: worldPt.y, fz: worldPt.z, dim: sceneManager.currentDimension)
                    _ = wm.open(.waila)
                }
        )
        // 1-hand pinch & drag: scoped to 3D handles & world chunks so SwiftUI attachment buttons (`X`, `-`, `...`) receive uncontested clicks
        .simultaneousGesture(
            DragGesture()
                .targetedToEntity(where: .has(Spatial3DDragTargetComponent.self))
                .onChanged { value in
                    let panTranslation: () -> SIMD3<Float> = {
                        if let parent = sceneManager.dioramaContainer.parent {
                            let d = value.convert(value.translation3D, from: .local, to: parent)
                            return SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                        }
                        let d = value.convert(value.translation3D, from: .local, to: .scene)
                        return SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                    }

                    if rs.activeWindowDragId == nil
                        && rs.activeWindowResizeId == nil
                        && !rs.isDraggingDockWorkspace
                        && !rs.isIgnoringChromeDrag
                        && rs.lastPanTranslation == nil {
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
                        } else if WMRig.isChromeEntity(value.entity) {
                            rs.isIgnoringChromeDrag = true
                        } else if !rs.isRotating && !rs.isMagnifying && !sceneManager.companionViewLocked {
                            rs.lastPanTranslation = panTranslation()
                        }
                    }

                    if rs.isIgnoringChromeDrag {
                        // Ignore drags initiated on SwiftUI window attachments / chrome so scrolling or sliders never pan the diorama
                    } else if rs.isDraggingDockWorkspace, let startWs = rs.dockDragStartWorkspacePos, let startLoc = rs.dockDragStartSceneLoc {
                        let cur = value.convert(value.location3D, from: .local, to: .scene)
                        let d = SIMD3<Float>(Float(cur.x), Float(cur.y), Float(cur.z)) - startLoc
                        let proposed = startWs + d
                        windowRig.orbitWorkspaceInTabletop(to: proposed)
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
                    } else if !rs.isRotating && !rs.isMagnifying && !sceneManager.companionViewLocked {
                        let cur = panTranslation()
                        let prev = rs.lastPanTranslation ?? cur
                        let step = cur - prev
                        rs.lastPanTranslation = cur
                        if simd_length(step) > 0.002 && sceneManager.companionFollowPlayer {
                            sceneManager.companionFollowPlayer = false
                        }
                        let next = sceneManager.dioramaOffset + step
                        sceneManager.dioramaOffset = SIMD3<Float>(
                            min(max(next.x, -0.72), 0.72),
                            min(max(next.y, -0.58), 0.36),
                            min(max(next.z, -0.45), 0.76)
                        )
                    } else {
                        // Keep pan baseline synced while 2-hand rotate/magnify is active so releasing 1 hand never teleports!
                        rs.lastPanTranslation = panTranslation()
                    }
                }
                .onEnded { _ in
                    if rs.isDraggingDockWorkspace {
                        rs.isDraggingDockWorkspace = false
                        rs.dockDragStartWorkspacePos = nil
                        rs.dockDragStartSceneLoc = nil
                        windowRig.isOrbitingWorkspace = false
                        wm.setWorkspaceAnchor(windowRig.workspaceRoot.position, for: .tabletop, recordUndo: true)
                    } else if let winId = rs.activeWindowDragId {
                        wm.endDrag(id: winId)
                        rs.activeWindowDragId = nil
                        rs.windowDragStartInWorkspace = nil
                    } else if let winId = rs.activeWindowResizeId {
                        wm.endResize(id: winId)
                        rs.activeWindowResizeId = nil
                        rs.windowDragStartInWorkspace = nil
                    }
                    rs.isIgnoringChromeDrag = false
                    rs.lastPanTranslation = nil
                }
        )
        // 2-hand rotate: spin the tabletop hologram smoothly around Y (respects Hands-Free View Lock!)
        .simultaneousGesture(
            RotateGesture3D(constrainedToAxis: .y)
                .targetedToEntity(where: .has(Spatial3DWorldTargetComponent.self))
                .onChanged { value in
                    if WMRig.isChromeEntity(value.entity) { return }
                    if rs.activeWindowDragId != nil || rs.activeWindowResizeId != nil || rs.isDraggingDockWorkspace { return }
                    if sceneManager.companionViewLocked { return }
                    rs.isRotating = true
                    if sceneManager.companionHeadingUp {
                        sceneManager.companionHeadingUp = false
                    }
                    let sign: Double = value.rotation.axis.y >= 0 ? 1.0 : -1.0
                    let curAngle = Float(value.rotation.angle.radians * sign)
                    let prevAngle = rs.lastRotateAngle ?? curAngle
                    rs.lastRotateAngle = curAngle
                    var stepYaw = curAngle - prevAngle
                    while stepYaw > .pi { stepYaw -= 2 * .pi }
                    while stepYaw < -.pi { stepYaw += 2 * .pi }
                    sceneManager.yawRadians += stepYaw
                }
                .onEnded { _ in
                    rs.isRotating = false
                    rs.lastRotateAngle = nil
                }
        )
        // 2-hand magnify: zoom in smoothly with incremental ratio (respects Hands-Free View Lock!)
        .simultaneousGesture(
            MagnifyGesture()
                .targetedToEntity(where: .has(Spatial3DWorldTargetComponent.self))
                .onChanged { value in
                    if WMRig.isChromeEntity(value.entity) { return }
                    if rs.activeWindowDragId != nil || rs.activeWindowResizeId != nil || rs.isDraggingDockWorkspace { return }
                    if sceneManager.companionViewLocked { return }
                    rs.isMagnifying = true
                    let curMag = max(Float(value.magnification), 0.05)
                    let prevMag = rs.lastMagnification ?? curMag
                    rs.lastMagnification = curMag
                    let stepRatio = curMag / max(prevMag, 0.05)
                    sceneManager.dioramaScale = min(max(sceneManager.dioramaScale * stepRatio, 0.003), 0.24)
                }
                .onEnded { _ in
                    rs.isMagnifying = false
                    rs.lastMagnification = nil
                }
        )
        // Native Apple visionOS HIG Bottom-Front Quick-Action Bar: mounted cleanly at the front-bottom lip
        // of the compact Tabletop volume (~1.0 m reach) with zero collision against spawned HUD windows above.
        .ornament(attachmentAnchor: .scene(.bottomFront), contentAlignment: .center) {
            HStack(spacing: 8) {
                Circle()
                    .fill(bridge.isConnected ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                    .padding(.leading, 6)

                if let topAlert = sceneManager.highestSeverityAlert {
                    let isFault = topAlert.severity == "fault"
                    let count = sceneManager.alertBeacons.count
                    Button {
                        focusHighestSeverityAlert(topAlert)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: isFault ? "bolt.trianglebadge.exclamationmark.fill" : "exclamationmark.triangle.fill")
                                .font(.caption.bold())
                            Text(count == 1 ? "Focus Fault" : "\(count) Faults")
                                .font(.caption.bold())
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 11)
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(isFault ? Color.red : Color.orange)
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                (isFault ? Color.red : Color.orange).opacity(0.75),
                                lineWidth: 1.6
                            )
                            .allowsHitTesting(false)
                    )
                    .contentShape(.hoverEffect, Capsule())
                    .hoverEffect(.highlight)
                    .help("Pause Follow, zoom 3D Desk Radar directly to \(topAlert.label), and inspect its live WAILA")
                }

                Button {
                    if sceneManager.companionFollowPlayer {
                        sceneManager.companionFollowPlayer = false
                    } else {
                        sceneManager.companionFollowPlayer = true
                        sceneManager.centerDioramaOnPlayer(preserveScaleAndYaw: true)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: sceneManager.companionFollowPlayer ? "location.fill" : "scope")
                        Text(sceneManager.companionFollowPlayer ? "Following" : "Follow")
                            .font(.caption.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(sceneManager.companionFollowPlayer ? Color.black : Color.white)
                    .padding(.horizontal, 11)
                    .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.companionFollowPlayer ? Color.cyan : Color.gray.opacity(0.32))
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                .help("Live-track your Minecraft player in the 3D Desk Radar")

                Button {
                    sceneManager.companionHeadingUp.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: sceneManager.companionHeadingUp ? "safari.fill" : "safari")
                        Text(sceneManager.companionHeadingUp ? "Heading" : "North")
                            .font(.caption.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.companionHeadingUp ? Color.blue : Color.gray.opacity(0.32))
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                .help("Rotate 3D radar to match your Minecraft look direction")

                Button {
                    sceneManager.companionAutoYSlice.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.stack.3d.down.right")
                        Text("Auto-Y")
                            .font(.caption.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.companionAutoYSlice ? Color.purple : Color.gray.opacity(0.32))
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                .help("Automatically peel roofs & surface terrain above your player Y")

                Button {
                    sceneManager.tabletopCompactUnderground.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: sceneManager.tabletopCompactUnderground ? "mountain.2.fill" : "cube.fill")
                        Text(sceneManager.tabletopCompactUnderground ? "Surface" : "Full Caves")
                            .font(.caption.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(sceneManager.tabletopCompactUnderground ? Color.black : Color.white)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.tabletopCompactUnderground ? Color.mint : Color.gray.opacity(0.32))
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                .help("Toggle Compact Underground (clean surface cutaway) vs Full Underground caves")

                Button {
                    sceneManager.resetDioramaView()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.caption.bold())
                        .foregroundStyle(Color.white)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .tint(Color.gray.opacity(0.32))
                .contentShape(.hoverEffect, Circle())
                .hoverEffect(.highlight)
                .help("Reset Tabletop zoom, pan, and rotation")

                Button {
                    sceneManager.companionDeskTiltEnabled.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: sceneManager.companionDeskTiltEnabled ? "ipad.landscape" : "rectangle")
                        Text(sceneManager.companionDeskTiltEnabled ? "20°" : "Flat")
                            .font(.caption.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.companionDeskTiltEnabled ? Color.teal : Color.gray.opacity(0.32))
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                .help("Toggle 20° desk-radar angle below your Virtual Monitor")

                Button {
                    sceneManager.cycleXRayFilter()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "eye")
                        Text(sceneManager.xrayFilter == .off ? "X-Ray" : sceneManager.xrayFilter.rawValue)
                            .font(.caption.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.xrayFilter == .off ? Color.gray.opacity(0.32) : Color.blue)
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                .help("Cycle X-Ray filter (Off / EU Power / GT Pipes / AE2)")

                Button {
                    sceneManager.companionViewLocked.toggle()
                } label: {
                    Image(systemName: sceneManager.companionViewLocked ? "lock.fill" : "lock.open")
                        .font(.callout.bold())
                        .foregroundStyle(sceneManager.companionViewLocked ? Color.black : Color.white)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .tint(sceneManager.companionViewLocked ? Color.yellow : Color.gray.opacity(0.32))
                .contentShape(.hoverEffect, Circle())
                .hoverEffect(.highlight)
                .help("Lock Tabletop gestures while typing & mousing on your Virtual Monitor")

                Button {
                    if sceneManager.isCompanionWindowOpen {
                        dismissWindow(id: "ControlHub")
                    } else if !sceneManager.isControlHubOpenRequested {
                        sceneManager.markControlHubOpenRequested()
                        openWindow(id: "ControlHub")
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "slider.horizontal.3")
                        Text("Control Hub")
                            .font(.caption.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 11)
                    .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.isCompanionWindowOpen ? Color.green.opacity(0.75) : Color.cyan)
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                .help("Open native XROS Control Hub window for Settings, GUI Maker, Presets & Window Management")

                Button {
                    enterFullScaleSpace()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "visionpro")
                        Text("1:1")
                            .font(.caption.bold())
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(Color.indigo)
                .disabled(sceneManager.isTransitioningSpace)
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .glassBackgroundEffect(in: Capsule())
        }
    }

    private func enterFullScaleSpace() {
        guard !sceneManager.isTransitioningSpace, !sceneManager.isImmersiveOpen else { return }
        sceneManager.isTransitioningSpace = true
        Task {
            defer { sceneManager.isTransitioningSpace = false }
            let res = await openImmersiveSpace(id: "FullScaleSpace")
            if case .opened = res {
                sceneManager.isImmersiveOpen = true
                dismissWindow(id: "TabletopVolume")
                if sceneManager.activeDioramaId == rs.instanceId {
                    sceneManager.isTabletopOpen = false
                }
            }
        }
    }

    private func focusHighestSeverityAlert(_ alert: AlertBeacon) {
        sceneManager.focusTabletopOn(x: alert.x, y: alert.y, z: alert.z)
        bridge.sendInspectRequest(
            fx: Float(alert.x) + 0.5,
            fy: Float(alert.y) + 0.5,
            fz: Float(alert.z) + 0.5,
            dim: sceneManager.currentDimension
        )
        _ = wm.open(.waila)
    }

    private func updateTabletopSun(_ sun: DirectionalLight) {
        let l = sceneManager.computeSunLighting(distance: 1.6)
        sun.light.intensity = l.intensity * 0.92
        sun.light.color = l.color
        sun.look(at: .zero, from: l.pos, relativeTo: nil)
        rs.tabletopFillLight?.light.intensity = l.fillIntensity * 0.92
        rs.tabletopFillLight?.light.color = l.fillColor

        if rs.lastAppliedShadows != sceneManager.tabletopShadowsEnabled {
            rs.lastAppliedShadows = sceneManager.tabletopShadowsEnabled
            sun.shadow = sceneManager.tabletopShadowsEnabled
                ? DirectionalLightComponent.Shadow(maximumDistance: 2.5, depthBias: 0.03)
                : nil
        }
        let activeW: WeatherKind = (sceneManager.weatherFxEnabled && sceneManager.currentDimension == 0)
            ? sceneManager.effectiveWeather
            : .clear
        if rs.lastAppliedWeather != activeW || rs.lastAppliedWeatherFx != sceneManager.weatherFxEnabled {
            rs.lastAppliedWeather = activeW
            rs.lastAppliedWeatherFx = sceneManager.weatherFxEnabled
            SkyDomeBuilder.configureWeatherEmitter(on: rs.tabletopWeatherRoot, weather: activeW, isTabletop: true)
        }
    }
}
