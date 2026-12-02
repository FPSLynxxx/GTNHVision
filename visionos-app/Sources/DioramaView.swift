import SwiftUI
import RealityKit
import simd

struct DioramaView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var profiler: PerfProfiler
    @Environment(\.openWindow) private var openWindow

    @State private var dragStartYaw: Float = 0.0
    @State private var pinchStartScale: Float = 0.0068
    @State private var frameSub: EventSubscription?
    @State private var tabletopSun: DirectionalLight?

    var body: some View {
        RealityView { content in
            sceneManager.attachToDiorama()
            if sceneManager.dioramaContainer.parent == nil {
                content.add(sceneManager.dioramaContainer)
            }
            updateDioramaTransform()

            // Permanent subtle 3D pedestal disc so the tabletop stays visible when moving or before connecting
            var pedMat = PhysicallyBasedMaterial()
            pedMat.baseColor = .init(tint: UIColor(red: 0.14, green: 0.17, blue: 0.24, alpha: 1.0))
            pedMat.roughness = .init(floatLiteral: 0.45)
            pedMat.blending = .transparent(opacity: .init(scale: 0.42))
            let pedestal = ModelEntity(
                mesh: .generateCylinder(height: 0.012, radius: 0.46),
                materials: [pedMat]
            )
            pedestal.position = SIMD3<Float>(0, -0.36, 0)
            content.add(pedestal)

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
        } update: { _ in
            if !sceneManager.isImmersiveOpen {
                sceneManager.attachToDiorama()
            }
            updateDioramaTransform()
            if let sun = tabletopSun {
                updateTabletopSun(sun)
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
        .simultaneousGesture(
            DragGesture()
                .onChanged { value in
                    sceneManager.yawRadians = dragStartYaw + Float(value.translation.width) * 0.008
                }
                .onEnded { _ in
                    dragStartYaw = sceneManager.yawRadians
                }
        )
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    let next = pinchStartScale * Float(value.magnification)
                    sceneManager.dioramaScale = min(max(next, 0.003), 0.10)
                }
                .onEnded { _ in
                    pinchStartScale = sceneManager.dioramaScale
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
            translation: SIMD3<Float>(0, -0.06, 0)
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
