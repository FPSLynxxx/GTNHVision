import SwiftUI
import RealityKit
import simd

@MainActor
private final class DioramaRenderState {
    var activeWindowDragId: String? = nil
    var activeWindowResizeId: String? = nil
    var windowDragStartInWorkspace: SIMD3<Float>? = nil
    var isDraggingDockWorkspace: Bool = false
    var dockDragStartWorkspacePos: SIMD3<Float>? = nil
    var dockDragStartSceneLoc: SIMD3<Float>? = nil
    var lastPanTranslation: SIMD3<Float>? = nil
    var isRotating: Bool = false
    var lastRotateAngle: Float? = nil
    var isMagnifying: Bool = false
    var lastMagnification: Float? = nil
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
    @EnvironmentObject private var windowManager: SpatialWindowManager
    @EnvironmentObject private var dashboardStore: CustomDashboardStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissWindow) private var dismissWindow

    @State private var windowRig = SpatialWindowRig()
    @State private var rs = DioramaRenderState()
    @State private var alertPulse: Bool = false

    var body: some View {
        RealityView { content, attachments in
            sceneManager.attachToDiorama()
            sceneManager.dioramaContainer.removeFromParent()
            content.add(sceneManager.dioramaContainer)
            sceneManager.applyDioramaTransform()

            // Mount detached SpatialWindowManager workspace & Interaction Pill cleanly BEHIND (-Z) and ABOVE (+Y)
            // the close-low Tabletop 3D hologram so the pill & UIs stay in clear sightlines (never below/behind the player)!
            windowRig.workspaceRoot.removeFromParent()
            windowRig.workspaceRoot.position = windowManager.workspaceAnchor(for: .tabletop)
            windowRig.workspaceRoot.scale = SIMD3<Float>(repeating: 0.80)
            content.add(windowRig.workspaceRoot)

            windowRig.statusBarRoot.removeFromParent()
            windowRig.statusBarRoot.position = SIMD3<Float>(0, 0.56, -0.26)
            content.add(windowRig.statusBarRoot)

            windowRig.sync(
                manager: windowManager,
                attachments: attachments,
                dockPosition: SIMD3<Float>(0, -0.22, 0.06),
                sceneManager: sceneManager,
                isImmersive: false,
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
            rs.tabletopWeatherRoot.position = SIMD3<Float>(0, 0.14, 0.44)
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
                    manager: windowManager,
                    sceneManager: sceneManager,
                    isImmersive: false,
                    headWorldPos: nil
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
            if !sceneManager.isImmersiveOpen {
                sceneManager.attachToDiorama()
            }
            if let sun = rs.tabletopSun {
                updateTabletopSun(sun)
            }
            windowRig.sync(
                manager: windowManager,
                attachments: attachments,
                dockPosition: SIMD3<Float>(0, -0.22, 0.06),
                sceneManager: sceneManager,
                isImmersive: false
            )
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
                        .environmentObject(dashboardStore)
                }
            }
        }
        .onAppear {
            sceneManager.isTabletopOpen = true
            sceneManager.isMixedTabletopMode = true
            sceneManager.dioramaContainer.isEnabled = true
            sceneManager.attachToDiorama()
            sceneManager.applyDioramaTransform()
            sceneManager.onToggleTabletopFullScale = nil
            sceneManager.onResetMixedTabletop = {
                sceneManager.resetDioramaView()
            }
            windowManager.setActiveMode(.tabletop)
            windowManager.onRecenterWorkspace = {
                windowManager.resetWorkspaceAnchor(for: .tabletop)
            }
            windowManager.onWorkspaceAnchorChanged = { mode, anchor in
                guard mode == .tabletop else { return }
                windowRig.orbitWorkspaceInTabletop(to: anchor)
            }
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
                let hasOpenDash = windowManager.visibleWindows.contains { $0.kind == .dashboards }
                if hasOpenDash {
                    dashboardStore.recordTelemetry(tick, alertCount: sceneManager.alertBeacons.count)
                    let assigned = dashboardStore.allAssignedBlockCoords
                    if !assigned.isEmpty {
                        bridge.sendWidgetPoll(coords: assigned)
                    }
                }
                windowManager.pollNextLivePinnedWaila(using: bridge)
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
                bridge.sendCameraFocus(
                    dim: sceneManager.currentDimension,
                    x: 0, y: 8, z: 0,
                    immersive: false,
                    nearRadius: UInt8(clamping: sceneManager.nearChunkRadius),
                    dhEnabled: false
                )
            }
            if bridge.isConnected {
                windowManager.validatePersistedLockedElements(using: bridge)
                bridge.sendCameraFocus(
                    dim: sceneManager.currentDimension,
                    x: 0, y: 8, z: 0,
                    immersive: false,
                    nearRadius: UInt8(clamping: sceneManager.nearChunkRadius),
                    dhEnabled: false
                )
                sceneManager.centerDioramaOnPlayer(preserveScaleAndYaw: true)
            } else {
                bridge.connect()
            }
        }
        .onDisappear {
            rs.frameSub?.cancel()
            rs.frameSub = nil
            windowRig.teardown()
            sceneManager.dioramaContainer.removeFromParent()
            sceneManager.isTabletopOpen = false
        }
        // Quick gaze + pinch: VR Tap-to-Inspect any block on the tabletop (respects Hands-Free View Lock!)
        .simultaneousGesture(
            SpatialTapGesture()
                .targetedToAnyEntity()
                .onEnded { value in
                    if SpatialWindowRig.isWindowChromeEntity(value.entity) { return }
                    if sceneManager.companionViewLocked { return }
                    if value.entity.name == "TabletopPedestal" {
                        if windowManager.window(kind: .inspector)?.pinMode == .floating {
                            windowManager.close(.inspector)
                        }
                        return
                    }
                    let localPt = value.convert(value.location3D, from: .local, to: sceneManager.worldRoot)
                    let worldPt = sceneManager.worldCoordinates(
                        forWorldRootLocalPoint: SIMD3<Float>(Float(localPt.x), Float(localPt.y), Float(localPt.z))
                    )
                    bridge.sendInspectRequest(fx: worldPt.x, fy: worldPt.y, fz: worldPt.z, dim: sceneManager.currentDimension)
                    windowManager.open(.inspector)
                }
        )
        // 1-hand pinch & drag: intercepts SpatialWindow Grab/Resize & Taskbar Workspace handles first, otherwise pans diorama
        .simultaneousGesture(
            DragGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    if rs.activeWindowDragId == nil && rs.activeWindowResizeId == nil && !rs.isDraggingDockWorkspace && rs.lastPanTranslation == nil {
                        if SpatialWindowRig.isDockGrabEntity(value.entity) {
                            rs.isDraggingDockWorkspace = true
                            rs.dockDragStartWorkspacePos = windowRig.workspaceRoot.position
                            let loc = value.convert(value.location3D, from: .local, to: .scene)
                            rs.dockDragStartSceneLoc = SIMD3<Float>(Float(loc.x), Float(loc.y), Float(loc.z))
                            windowRig.isDraggingDock = true
                        } else if let winId = SpatialWindowRig.grabWindowId(from: value.entity) {
                            rs.activeWindowDragId = winId
                            let loc = value.convert(value.location3D, from: .local, to: windowRig.workspaceRoot)
                            rs.windowDragStartInWorkspace = SIMD3<Float>(Float(loc.x), Float(loc.y), Float(loc.z))
                            windowManager.beginDrag(id: winId)
                        } else if let target = SpatialWindowRig.resizeTarget(from: value.entity) {
                            rs.activeWindowResizeId = target.id
                            let loc = value.convert(value.location3D, from: .local, to: windowRig.workspaceRoot)
                            rs.windowDragStartInWorkspace = SIMD3<Float>(Float(loc.x), Float(loc.y), Float(loc.z))
                            windowManager.beginResize(id: target.id, corner: target.corner)
                        } else if !rs.isRotating && !rs.isMagnifying && !sceneManager.companionViewLocked {
                            let d0 = value.convert(value.translation3D, from: .local, to: .scene)
                            rs.lastPanTranslation = SIMD3<Float>(Float(d0.x), Float(d0.y), Float(d0.z))
                        }
                    }

                    if rs.isDraggingDockWorkspace, let startWs = rs.dockDragStartWorkspacePos, let startLoc = rs.dockDragStartSceneLoc {
                        let cur = value.convert(value.location3D, from: .local, to: .scene)
                        let d = SIMD3<Float>(Float(cur.x), Float(cur.y), Float(cur.z)) - startLoc
                        let proposed = startWs + d
                        windowRig.orbitWorkspaceInTabletop(to: proposed)
                    } else if let winId = rs.activeWindowDragId, let startLoc = rs.windowDragStartInWorkspace {
                        let cur = value.convert(value.location3D, from: .local, to: windowRig.workspaceRoot)
                        let d = SIMD3<Float>(Float(cur.x), Float(cur.y), Float(cur.z)) - startLoc
                        windowManager.updateDrag(id: winId, deltaWorkspace: d)
                        windowRig.applyLiveTransforms(manager: windowManager)
                    } else if let winId = rs.activeWindowResizeId, let startLoc = rs.windowDragStartInWorkspace {
                        let cur = value.convert(value.location3D, from: .local, to: windowRig.workspaceRoot)
                        let d = SIMD3<Float>(Float(cur.x), Float(cur.y), Float(cur.z)) - startLoc
                        windowManager.updateResize(id: winId, deltaWorkspace: d)
                        windowRig.applyLiveTransforms(manager: windowManager)
                    } else if !rs.isRotating && !rs.isMagnifying && !sceneManager.companionViewLocked {
                        let d = value.convert(value.translation3D, from: .local, to: .scene)
                        let cur = SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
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
                        let d = value.convert(value.translation3D, from: .local, to: .scene)
                        rs.lastPanTranslation = SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                    }
                }
                .onEnded { _ in
                    if rs.isDraggingDockWorkspace {
                        rs.isDraggingDockWorkspace = false
                        rs.dockDragStartWorkspacePos = nil
                        rs.dockDragStartSceneLoc = nil
                        windowRig.isDraggingDock = false
                        windowManager.setWorkspaceAnchor(windowRig.workspaceRoot.position, for: .tabletop)
                    } else if let winId = rs.activeWindowDragId {
                        windowManager.endDrag(id: winId)
                        rs.activeWindowDragId = nil
                        rs.windowDragStartInWorkspace = nil
                    } else if let winId = rs.activeWindowResizeId {
                        windowManager.endResize(id: winId)
                        rs.activeWindowResizeId = nil
                        rs.windowDragStartInWorkspace = nil
                    }
                    rs.lastPanTranslation = nil
                }
        )
        // 2-hand rotate: spin the tabletop hologram smoothly around Y (respects Hands-Free View Lock!)
        .simultaneousGesture(
            RotateGesture3D(constrainedToAxis: .y)
                .targetedToAnyEntity()
                .onChanged { value in
                    if SpatialWindowRig.isWindowChromeEntity(value.entity) { return }
                    if sceneManager.companionViewLocked { return }
                    rs.isRotating = true
                    if sceneManager.companionHeadingUp {
                        sceneManager.companionHeadingUp = false
                    }
                    let sign: Double = value.rotation.axis.y >= 0 ? 1.0 : -1.0
                    let curAngle = Float(value.rotation.angle.radians * sign)
                    let prevAngle = rs.lastRotateAngle ?? curAngle
                    rs.lastRotateAngle = curAngle
                    sceneManager.yawRadians += (curAngle - prevAngle)
                }
                .onEnded { _ in
                    rs.isRotating = false
                    rs.lastRotateAngle = nil
                }
        )
        // 2-hand magnify: zoom in smoothly with incremental ratio (respects Hands-Free View Lock!)
        .simultaneousGesture(
            MagnifyGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    if SpatialWindowRig.isWindowChromeEntity(value.entity) { return }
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
        // Native Apple visionOS HIG Top-Back Virtual-Monitor Companion Bar: mounted BEHIND and ABOVE the
        // desk-radar sphere (right beneath your Virtual Monitor bezel) so it stays unobstructed & clickable!
        .ornament(attachmentAnchor: .scene(.topBack), contentAlignment: .center) {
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
                        .frame(minHeight: 40)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(isFault ? Color.red : Color.orange)
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                (isFault ? Color.red : Color.orange).opacity(alertPulse ? 0.95 : 0.20),
                                lineWidth: alertPulse ? 2.5 : 1.0
                            )
                            .scaleEffect(alertPulse ? 1.05 : 1.0)
                    )
                    .hoverEffect(.highlight)
                    .help("Pause Follow, zoom 3D Desk Radar directly to \(topAlert.label), and inspect its live WAILA")
                    .onAppear {
                        alertPulse = false
                        withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                            alertPulse = true
                        }
                    }
                    .onDisappear {
                        alertPulse = false
                    }
                }

                Button {
                    if sceneManager.companionFollowPlayer {
                        sceneManager.centerDioramaOnPlayer(preserveScaleAndYaw: true)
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
                    .frame(minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.companionFollowPlayer ? Color.cyan : Color.gray.opacity(0.32))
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
                    .frame(minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.companionHeadingUp ? Color.blue : Color.gray.opacity(0.32))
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
                    .frame(minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.companionAutoYSlice ? Color.purple : Color.gray.opacity(0.32))
                .hoverEffect(.highlight)
                .help("Automatically peel roofs & surface terrain above your player Y")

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
                    .frame(minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.companionDeskTiltEnabled ? Color.teal : Color.gray.opacity(0.32))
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
                    .frame(minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.xrayFilter == .off ? Color.gray.opacity(0.32) : Color.blue)
                .hoverEffect(.highlight)
                .help("Cycle X-Ray filter (Off / EU Power / GT Pipes / AE2)")

                Button {
                    sceneManager.companionViewLocked.toggle()
                } label: {
                    Image(systemName: sceneManager.companionViewLocked ? "lock.fill" : "lock.open")
                        .font(.callout.bold())
                        .foregroundStyle(sceneManager.companionViewLocked ? Color.black : Color.white)
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .tint(sceneManager.companionViewLocked ? Color.yellow : Color.gray.opacity(0.32))
                .hoverEffect(.highlight)
                .help("Lock Tabletop gestures while typing & mousing on your Virtual Monitor")

                Button {
                    openWindow(id: "CompanionWindow")
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sidebar.right")
                        Text("Side HUD")
                            .font(.caption.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 11)
                    .frame(minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.isCompanionWindowOpen ? Color.green.opacity(0.75) : Color.gray.opacity(0.32))
                .hoverEffect(.highlight)
                .help("Open detachable 2D Side-HUD window to park beside your Virtual Monitor")

                Button {
                    guard !sceneManager.isTransitioningSpace else { return }
                    sceneManager.isTransitioningSpace = true
                    Task {
                        defer { sceneManager.isTransitioningSpace = false }
                        let res = await openImmersiveSpace(id: "FullScaleSpace")
                        if case .opened = res {
                            sceneManager.isImmersiveOpen = true
                            bridge.sendCameraFocus(
                                dim: sceneManager.currentDimension,
                                x: 0, y: 8, z: 0,
                                immersive: true,
                                nearRadius: UInt8(clamping: sceneManager.nearChunkRadius),
                                dhEnabled: sceneManager.dhLodEnabled
                            )
                            dismissWindow(id: "TabletopVolume")
                            sceneManager.isTabletopOpen = false
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "visionpro")
                        Text("1:1")
                            .font(.caption.bold())
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(Color.indigo)
                .hoverEffect(.highlight)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .glassBackgroundEffect(in: Capsule())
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
        windowManager.open(.inspector)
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
