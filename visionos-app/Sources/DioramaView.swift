import SwiftUI
import RealityKit
import simd

struct DioramaView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var windowManager: SpatialWindowManager

    @State private var windowRig = SpatialWindowRig()
    @State private var activeWindowDragId: String? = nil
    @State private var activeWindowResizeId: String? = nil
    @State private var isDraggingDockWorkspace: Bool = false
    @State private var dockDragStartWorkspacePos: SIMD3<Float>? = nil
    @State private var dragStartOffset: SIMD3<Float>? = nil
    @State private var rotateStartYaw: Float? = nil
    @State private var pinchStartScale: Float? = nil
    @State private var frameSub: EventSubscription?
    @State private var tabletopSun: DirectionalLight?
    @State private var tabletopFillLight: DirectionalLight?
    @State private var lastAppliedTimeOfDay: TimeOfDay? = nil
    @State private var lastAppliedShadows: Bool? = nil

    var body: some View {
        RealityView { content, attachments in
            sceneManager.attachToDiorama()
            sceneManager.dioramaContainer.removeFromParent()
            content.add(sceneManager.dioramaContainer)
            updateDioramaTransform()

            // Subtle 3D pedestal disc positioned cleanly at the bottom of the expanded 2.00m x 1.35m x 1.85m volume
            var pedMat = PhysicallyBasedMaterial()
            pedMat.baseColor = .init(tint: UIColor(red: 0.14, green: 0.17, blue: 0.24, alpha: 1.0))
            pedMat.roughness = .init(floatLiteral: 0.45)
            pedMat.blending = .transparent(opacity: .init(scale: 0.36))
            let pedestal = ModelEntity(
                mesh: .generateCylinder(height: 0.012, radius: 0.56),
                materials: [pedMat]
            )
            pedestal.name = "TabletopPedestal"
            pedestal.position = SIMD3<Float>(0, -0.52, 0.08)
            pedestal.components.set(InputTargetComponent())
            pedestal.components.set(CollisionComponent(shapes: [.generateBox(size: SIMD3<Float>(1.12, 0.04, 1.12))]))
            content.add(pedestal)

            // Mount detached SpatialWindowManager workspace comfortably inside the expanded volume
            windowRig.workspaceRoot.removeFromParent()
            windowRig.workspaceRoot.position = SIMD3<Float>(0, 0.02, 0.52)
            windowRig.workspaceRoot.scale = SIMD3<Float>(repeating: 0.78)
            content.add(windowRig.workspaceRoot)

            windowRig.statusBarRoot.removeFromParent()
            windowRig.statusBarRoot.position = SIMD3<Float>(0, 0.54, 0.52)
            content.add(windowRig.statusBarRoot)

            windowRig.sync(
                manager: windowManager,
                attachments: attachments,
                dockPosition: SIMD3<Float>(0, -0.46, 0.04),
                sceneManager: sceneManager,
                isImmersive: false,
                force: true
            )

            let sun = DirectionalLight()
            sun.name = "TabletopSun"
            content.add(sun)
            tabletopSun = sun

            // Soft opposite sky/bounce fill light so back-facing sides of machines/chests never crush to black
            let fill = DirectionalLight()
            fill.name = "TabletopFillLight"
            fill.light.intensity = 1050
            fill.light.color = UIColor(red: 0.86, green: 0.91, blue: 1.0, alpha: 1.0)
            fill.look(at: .zero, from: SIMD3<Float>(-0.9, 0.8, -1.0), relativeTo: nil)
            content.add(fill)
            tabletopFillLight = fill
            updateTabletopSun(sun)

            frameSub = content.subscribe(to: SceneEvents.Update.self) { event in
                windowRig.stepAnimations(
                    dt: Float(event.deltaTime),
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
                        xrayFilter: sceneManager.xrayFilter.rawValue,
                        maxY: (sceneManager.maxSubchunkY + 1) * 16
                    )
                }
            }
        } update: { _, attachments in
            if !sceneManager.isImmersiveOpen {
                sceneManager.attachToDiorama()
            }
            updateDioramaTransform()
            if let sun = tabletopSun {
                updateTabletopSunIfNeeded(sun)
            }
            windowRig.sync(
                manager: windowManager,
                attachments: attachments,
                dockPosition: SIMD3<Float>(0, -0.46, 0.04),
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
                }
            }
        }
        .onAppear {
            sceneManager.isTabletopOpen = true
            windowManager.setActiveMode(.tabletop)
            windowManager.onRecenterWorkspace = nil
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
        }
        .onDisappear {
            frameSub?.cancel()
            frameSub = nil
            windowRig.teardown()
            sceneManager.dioramaContainer.removeFromParent()
            sceneManager.isTabletopOpen = false
        }
        // Quick gaze + pinch: VR Tap-to-Inspect any block on the tabletop
        .simultaneousGesture(
            SpatialTapGesture()
                .targetedToAnyEntity()
                .onEnded { value in
                    if SpatialWindowRig.isWindowChromeEntity(value.entity) { return }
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
                    bridge.sendInspectRequest(fx: worldPt.x, fy: worldPt.y, fz: worldPt.z)
                    windowManager.open(.inspector)
                }
        )
        // 1-hand pinch & drag: intercepts SpatialWindow Grab/Resize & Taskbar Workspace handles first, otherwise pans diorama
        .simultaneousGesture(
            DragGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    if activeWindowDragId == nil && activeWindowResizeId == nil && !isDraggingDockWorkspace && dragStartOffset == nil {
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
                        } else {
                            dragStartOffset = sceneManager.dioramaOffset
                        }
                    }

                    if isDraggingDockWorkspace, let startWs = dockDragStartWorkspacePos {
                        let d = value.convert(value.translation3D, from: .local, to: .scene)
                        let next = SIMD3<Float>(
                            min(max(startWs.x + Float(d.x), -0.65), 0.65),
                            min(max(startWs.y + Float(d.y), -0.40), 0.45),
                            min(max(startWs.z + Float(d.z),  0.05), 0.78)
                        )
                        windowRig.animateWorkspace(toPosition: next, orientation: windowRig.workspaceRoot.orientation, immediate: true)
                    } else if let winId = activeWindowDragId {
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
                        let start = dragStartOffset ?? sceneManager.dioramaOffset
                        // Expanded Tabletop bounds so you can pull the base right up close without cutting off!
                        sceneManager.dioramaOffset = SIMD3<Float>(
                            min(max(start.x + delta.x, -0.92), 0.92),
                            min(max(start.y + delta.y, -0.58), 0.58),
                            min(max(start.z + delta.z, -0.88), 0.88)
                        )
                    }
                }
                .onEnded { _ in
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
                    }
                    dragStartOffset = nil
                }
        )
        // 2-hand rotate: spin the tabletop hologram smoothly around Y
        .simultaneousGesture(
            RotateGesture3D(constrainedToAxis: .y)
                .targetedToAnyEntity()
                .onChanged { value in
                    if SpatialWindowRig.isWindowChromeEntity(value.entity) { return }
                    if rotateStartYaw == nil {
                        rotateStartYaw = sceneManager.yawRadians
                    }
                    let sign: Double = value.rotation.axis.y >= 0 ? 1.0 : -1.0
                    let deltaYaw = Float(value.rotation.angle.radians * sign)
                    sceneManager.yawRadians = (rotateStartYaw ?? 0.0) + deltaYaw
                }
                .onEnded { _ in
                    rotateStartYaw = nil
                }
        )
        // 2-hand magnify: zoom in much closer on your machines without needing to move the system window!
        .simultaneousGesture(
            MagnifyGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    if SpatialWindowRig.isWindowChromeEntity(value.entity) { return }
                    if pinchStartScale == nil {
                        pinchStartScale = sceneManager.dioramaScale
                    }
                    let base = pinchStartScale ?? sceneManager.dioramaScale
                    let next = base * Float(value.magnification)
                    sceneManager.dioramaScale = min(max(next, 0.003), 0.18)
                }
                .onEnded { _ in
                    pinchStartScale = nil
                }
        )
    }

    private func updateDioramaTransform() {
        let rotY = simd_quatf(angle: sceneManager.yawRadians, axis: SIMD3<Float>(0, 1, 0))
        sceneManager.dioramaContainer.transform = Transform(
            scale: SIMD3<Float>(repeating: sceneManager.dioramaScale),
            rotation: rotY,
            translation: sceneManager.dioramaOffset
        )
    }

    private func updateTabletopSunIfNeeded(_ sun: DirectionalLight) {
        if lastAppliedTimeOfDay == sceneManager.timeOfDay && lastAppliedShadows == sceneManager.tabletopShadowsEnabled {
            return
        }
        updateTabletopSun(sun)
    }

    private func updateTabletopSun(_ sun: DirectionalLight) {
        lastAppliedTimeOfDay = sceneManager.timeOfDay
        lastAppliedShadows = sceneManager.tabletopShadowsEnabled
        switch sceneManager.timeOfDay {
        case .day:
            sun.light.intensity = 2200
            sun.light.color = .white
            sun.look(at: .zero, from: SIMD3<Float>(0.6, 1.4, 0.7), relativeTo: nil)
            tabletopFillLight?.light.intensity = 1150
            tabletopFillLight?.light.color = UIColor(red: 0.86, green: 0.91, blue: 1.0, alpha: 1.0)
        case .sunset:
            sun.light.intensity = 1600
            sun.light.color = UIColor(red: 1.0, green: 0.72, blue: 0.48, alpha: 1.0)
            sun.look(at: .zero, from: SIMD3<Float>(1.4, 0.45, 0.4), relativeTo: nil)
            tabletopFillLight?.light.intensity = 820
            tabletopFillLight?.light.color = UIColor(red: 0.74, green: 0.68, blue: 0.92, alpha: 1.0)
        case .night:
            sun.light.intensity = 550
            sun.light.color = UIColor(red: 0.58, green: 0.68, blue: 1.0, alpha: 1.0)
            sun.look(at: .zero, from: SIMD3<Float>(-0.8, 1.2, -0.6), relativeTo: nil)
            tabletopFillLight?.light.intensity = 380
            tabletopFillLight?.light.color = UIColor(red: 0.46, green: 0.54, blue: 0.80, alpha: 1.0)
        }
        if sceneManager.tabletopShadowsEnabled {
            sun.shadow = DirectionalLightComponent.Shadow(maximumDistance: 2.5, depthBias: 0.03)
        } else {
            sun.shadow = nil
        }
    }
}
