import SwiftUI
import RealityKit
import simd

struct DioramaView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var profiler: PerfProfiler
    @Environment(\.openWindow) private var openWindow

    @State private var dragStartOffset: SIMD3<Float>? = nil
    @State private var rotateStartYaw: Float? = nil
    @State private var pinchStartScale: Float? = nil
    @State private var frameSub: EventSubscription?
    @State private var tabletopSun: DirectionalLight?

    var body: some View {
        RealityView { content, attachments in
            sceneManager.attachToDiorama()
            if sceneManager.dioramaContainer.parent == nil {
                content.add(sceneManager.dioramaContainer)
            }
            updateDioramaTransform()

            // Permanent subtle 3D pedestal disc (interactive fallback handle below the blocks, never blocking gaze-taps)
            var pedMat = PhysicallyBasedMaterial()
            pedMat.baseColor = .init(tint: UIColor(red: 0.14, green: 0.17, blue: 0.24, alpha: 1.0))
            pedMat.roughness = .init(floatLiteral: 0.45)
            pedMat.blending = .transparent(opacity: .init(scale: 0.42))
            let pedestal = ModelEntity(
                mesh: .generateCylinder(height: 0.012, radius: 0.46),
                materials: [pedMat]
            )
            pedestal.name = "TabletopPedestal"
            pedestal.position = SIMD3<Float>(0, -0.36, 0)
            pedestal.components.set(InputTargetComponent())
            pedestal.components.set(CollisionComponent(shapes: [.generateBox(size: SIMD3<Float>(0.92, 0.04, 0.92))]))
            content.add(pedestal)

            if let card = attachments.entity(for: "InspectorCard") {
                card.position = SIMD3<Float>(0, 0.34, 0.10)
                card.components.set(BillboardComponent())
                content.add(card)
            }

            // Tabletop sun light with crisp miniature shadows
            let sun = DirectionalLight()
            sun.name = "TabletopSun"
            content.add(sun)
            tabletopSun = sun
            updateTabletopSun(sun)

            frameSub = content.subscribe(to: SceneEvents.Update.self) { event in
                if !sceneManager.isImmersiveOpen {
                    profiler.recordFrame(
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
        } update: { content, attachments in
            if !sceneManager.isImmersiveOpen {
                sceneManager.attachToDiorama()
            }
            updateDioramaTransform()
            if let sun = tabletopSun {
                updateTabletopSun(sun)
            }
            if let card = attachments.entity(for: "InspectorCard") {
                if card.parent == nil {
                    card.position = SIMD3<Float>(0, 0.34, 0.10)
                    card.components.set(BillboardComponent())
                    content.add(card)
                }
                card.isEnabled = sceneManager.inspectedBlock != nil || sceneManager.isLiveGuiOpen
            }
        } attachments: {
            Attachment(id: "InspectorCard") {
                if sceneManager.inspectedBlock != nil || sceneManager.isLiveGuiOpen {
                    InspectorCardView(
                        result: sceneManager.inspectedBlock,
                        liveGuiImage: sceneManager.liveGuiImage,
                        isLiveGuiOpen: sceneManager.isLiveGuiOpen,
                        isImmersive: false,
                        onOpenGui: {
                            if let r = sceneManager.inspectedBlock {
                                bridge.sendGuiOpen(x: r.x, y: r.y, z: r.z)
                            }
                        },
                        onCloseGui: { bridge.sendGuiClose() },
                        onGuiClick: { nx, ny, btn in bridge.sendGuiClick(nx: nx, ny: ny, button: btn) },
                        onFlyHere: {},
                        onDismiss: { sceneManager.setInspectedBlock(nil) }
                    )
                }
            }
        }
        .onAppear {
            sceneManager.isTabletopOpen = true
            if !sceneManager.isControlPanelOpen {
                sceneManager.isControlPanelOpen = true
                openWindow(id: "ControlPanel")
            }
        }
        .onDisappear {
            sceneManager.isTabletopOpen = false
        }
        // Quick gaze + single pinch: VR Tap-to-Inspect any block on the tabletop
        .simultaneousGesture(
            SpatialTapGesture()
                .targetedToAnyEntity()
                .onEnded { value in
                    if value.entity.name == "TabletopPedestal" {
                        sceneManager.setInspectedBlock(nil)
                        return
                    }
                    let localPt = value.convert(value.location3D, from: .local, to: sceneManager.worldRoot)
                    let worldPt = sceneManager.worldCoordinates(
                        forWorldRootLocalPoint: SIMD3<Float>(Float(localPt.x), Float(localPt.y), Float(localPt.z))
                    )
                    bridge.sendInspectRequest(fx: worldPt.x, fy: worldPt.y, fz: worldPt.z)
                }
        )
        // 1-hand pinch & move: pan the tabletop hologram in 3D space
        .simultaneousGesture(
            DragGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    if dragStartOffset == nil {
                        dragStartOffset = sceneManager.dioramaOffset
                    }
                    let d = value.convert(value.translation3D, from: .local, to: .scene)
                    let delta = SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                    let start = dragStartOffset ?? sceneManager.dioramaOffset
                    sceneManager.dioramaOffset = SIMD3<Float>(
                        min(max(start.x + delta.x, -0.45), 0.45),
                        min(max(start.y + delta.y, -0.35), 0.35),
                        min(max(start.z + delta.z, -0.45), 0.45)
                    )
                }
                .onEnded { _ in
                    dragStartOffset = nil
                }
        )
        // 2-hand double-pinch & rotate: spin the tabletop hologram smoothly around Y
        .simultaneousGesture(
            RotateGesture3D(constrainedToAxis: .y)
                .targetedToAnyEntity()
                .onChanged { value in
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
        // 2-hand pinch & scale: zoom the tabletop hologram
        .simultaneousGesture(
            MagnifyGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    if pinchStartScale == nil {
                        pinchStartScale = sceneManager.dioramaScale
                    }
                    let base = pinchStartScale ?? sceneManager.dioramaScale
                    let next = base * Float(value.magnification)
                    sceneManager.dioramaScale = min(max(next, 0.003), 0.10)
                }
                .onEnded { _ in
                    pinchStartScale = nil
                }
        )
        // Minimal top-front pill only (so you can always reopen the detached Control Panel if closed)
        .ornament(attachmentAnchor: .scene(.topFront), contentAlignment: .bottom) {
            if sceneManager.showPerfHud {
                HStack(spacing: 12) {
                    Circle()
                        .fill(bridge.isConnected ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(String(format: "%.0f fps · %.1fms · %.0f MB", profiler.fps, profiler.avgFrameMs, profiler.rssMB))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.white)
                    Button {
                        if !sceneManager.isControlPanelOpen {
                            sceneManager.isControlPanelOpen = true
                            openWindow(id: "ControlPanel")
                        }
                    } label: {
                        Text("Controls")
                            .font(.caption.bold())
                            .foregroundStyle(sceneManager.isControlPanelOpen ? Color.secondary : Color.white)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 30)
                    }
                    .buttonStyle(.bordered)
                    .disabled(sceneManager.isControlPanelOpen)
                    .hoverEffect(.highlight)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassBackgroundEffect(in: Capsule())
                .padding(.bottom, 12)
            }
        }
    }

    private func updateDioramaTransform() {
        let rotY = simd_quatf(angle: sceneManager.yawRadians, axis: SIMD3<Float>(0, 1, 0))
        sceneManager.dioramaContainer.transform = Transform(
            scale: SIMD3<Float>(repeating: sceneManager.dioramaScale),
            rotation: rotY,
            translation: sceneManager.dioramaOffset
        )
    }

    private func updateTabletopSun(_ sun: DirectionalLight) {
        switch sceneManager.timeOfDay {
        case .day:
            sun.light.intensity = 2200
            sun.light.color = .white
            sun.look(at: .zero, from: SIMD3<Float>(0.6, 1.4, 0.7), relativeTo: nil)
        case .sunset:
            sun.light.intensity = 1600
            sun.light.color = UIColor(red: 1.0, green: 0.72, blue: 0.48, alpha: 1.0)
            sun.look(at: .zero, from: SIMD3<Float>(1.4, 0.45, 0.4), relativeTo: nil)
        case .night:
            sun.light.intensity = 550
            sun.light.color = UIColor(red: 0.58, green: 0.68, blue: 1.0, alpha: 1.0)
            sun.look(at: .zero, from: SIMD3<Float>(-0.8, 1.2, -0.6), relativeTo: nil)
        }
        if sceneManager.tabletopShadowsEnabled {
            sun.shadow = DirectionalLightComponent.Shadow(maximumDistance: 2.5, depthBias: 0.004)
        } else {
            sun.shadow = nil
        }
    }
}
