import SwiftUI
import RealityKit
import simd

struct DioramaView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var profiler: PerfProfiler
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    @State private var dioramaScale: Float = 0.009 // Fits 7x7 chunks cleanly inside 1.1m volumetric box
    @State private var yawRadians: Float = 0.45    // Strictly yaw-only: always level with horizon
    @State private var dragStartYaw: Float = 0.45
    @State private var pinchStartScale: Float = 0.009
    @State private var isImmersiveOpen: Bool = false
    @State private var showPerfHud: Bool = true
    @State private var frameSub: EventSubscription?

    var body: some View {
        RealityView { content in
            sceneManager.attachToDiorama()
            if sceneManager.dioramaContainer.parent == nil {
                content.add(sceneManager.dioramaContainer)
            }
            updateDioramaTransform()

            frameSub = content.subscribe(to: SceneEvents.Update.self) { event in
                if !isImmersiveOpen {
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
            if !isImmersiveOpen {
                sceneManager.attachToDiorama()
            }
            updateDioramaTransform()
        }
        .gesture(
            DragGesture()
                .onChanged { value in
                    // Yaw-only horizontal rotation keeps the base 100% level with the horizon
                    yawRadians = dragStartYaw + Float(value.translation.width) * 0.008
                }
                .onEnded { _ in
                    dragStartYaw = yawRadians
                }
        )
        .gesture(
            MagnifyGesture()
                .onChanged { value in
                    let next = pinchStartScale * Float(value.magnification)
                    dioramaScale = min(max(next, 0.004), 0.12)
                }
                .onEnded { _ in
                    pinchStartScale = dioramaScale
                }
        )
        .ornament(attachmentAnchor: .scene(.topFront), contentAlignment: .bottom) {
            if showPerfHud {
                perfOverlayCard
                    .padding(.bottom, 12)
            }
        }
        .ornament(attachmentAnchor: .scene(.bottomFront), contentAlignment: .top) {
            controlOrnamentDock
                .padding(.top, 16)
        }
    }

    private func updateDioramaTransform() {
        // Strictly around world Y axis (pitch = 0, roll = 0) -> always level with horizon
        let rotY = simd_quatf(angle: yawRadians, axis: SIMD3<Float>(0, 1, 0))
        sceneManager.dioramaContainer.transform = Transform(
            scale: SIMD3<Float>(repeating: dioramaScale),
            rotation: rotY,
            translation: SIMD3<Float>(0, -0.06, 0)
        )
    }

    private var perfOverlayCard: some View {
        HStack(spacing: 14) {
            HStack(spacing: 8) {
                Circle()
                    .fill(bridge.isConnected ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                Text(bridge.worldName)
                    .font(.subheadline.bold())
            }
            Divider().frame(height: 18)
            Label(String(format: "%.0f fps (%.1fms)", profiler.fps, profiler.avgFrameMs), systemImage: "speedometer")
            Label(String(format: "%.0f MB", profiler.rssMB), systemImage: "memorychip")
            Label("\(sceneManager.activeEntitiesCount) meshes", systemImage: "cube")
            Label("\(sceneManager.activeTriangles / 1000)k tris", systemImage: "triangle")
            if let t = bridge.telemetry {
                Label(String(format: "%.1f TPS", t.tps), systemImage: "gauge.high")
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(Color.primary)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .glassBackgroundEffect(in: Capsule())
    }

    private var controlOrnamentDock: some View {
        VStack(spacing: 10) {
            // Row 1: Connection + 1:1 ImmersiveSpace toggle + Perf HUD toggle
            HStack(spacing: 10) {
                TextField("Bridge Host:Port", text: $bridge.hostAddress)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 190)

                Button {
                    if bridge.isConnected {
                        bridge.disconnect()
                    } else {
                        bridge.connect()
                    }
                } label: {
                    Label(bridge.isConnected ? "Disconnect" : "Connect",
                          systemImage: bridge.isConnected ? "bolt.slash.fill" : "bolt.fill")
                        .frame(minWidth: 112, minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .tint(bridge.isConnected ? Color.red : Color.blue)
                .hoverEffect(.highlight)

                Button {
                    Task {
                        if isImmersiveOpen {
                            await dismissImmersiveSpace()
                            isImmersiveOpen = false
                            sceneManager.attachToDiorama()
                        } else {
                            let res = await openImmersiveSpace(id: "FullScaleSpace")
                            if case .opened = res {
                                isImmersiveOpen = true
                                bridge.sendCameraFocus(
                                    dim: 0, x: 0, y: 8, z: 0,
                                    immersive: true, nearRadius: 8, dhEnabled: true
                                )
                            }
                        }
                    }
                } label: {
                    Label(isImmersiveOpen ? "Exit 1:1" : "1:1 Space",
                          systemImage: isImmersiveOpen ? "arrow.down.right.and.arrow.up.left" : "visionpro")
                        .frame(minWidth: 108, minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .tint(isImmersiveOpen ? Color.orange : Color.indigo)
                .hoverEffect(.highlight)

                Button {
                    showPerfHud.toggle()
                } label: {
                    Image(systemName: "chart.bar.xaxis")
                        .frame(width: 44, height: 40)
                }
                .buttonStyle(.bordered)
                .hoverEffect(.highlight)

                Button("Reset") {
                    dioramaScale = 0.009
                    pinchStartScale = 0.009
                    yawRadians = 0.45
                    dragStartYaw = 0.45
                }
                .buttonStyle(.bordered)
                .frame(minHeight: 40)
                .hoverEffect(.highlight)
            }

            // Row 2: X-Ray filters + Y-Slice steppers & presets
            HStack(spacing: 8) {
                ForEach(XRayFilter.allCases) { filter in
                    let isSelected = sceneManager.xrayFilter == filter
                    Button {
                        sceneManager.xrayFilter = filter
                    } label: {
                        Text(filter.rawValue)
                            .font(.caption.weight(isSelected ? .bold : .regular))
                            .padding(.horizontal, 8)
                            .frame(minHeight: 38)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isSelected ? Color.cyan : Color.white.opacity(0.14))
                    .foregroundStyle(isSelected ? Color.black : Color.primary)
                    .hoverEffect(.highlight)
                }

                Divider().frame(height: 24)

                Button {
                    sceneManager.maxSubchunkY = max(0, sceneManager.maxSubchunkY - 1)
                } label: {
                    Image(systemName: "minus")
                        .frame(width: 36, height: 38)
                }
                .buttonStyle(.bordered)
                .hoverEffect(.highlight)

                Text("Y≤\((sceneManager.maxSubchunkY + 1) * 16)")
                    .font(.caption.monospacedDigit().bold())
                    .frame(width: 52, alignment: .center)

                Button {
                    sceneManager.maxSubchunkY = min(15, sceneManager.maxSubchunkY + 1)
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 36, height: 38)
                }
                .buttonStyle(.bordered)
                .hoverEffect(.highlight)

                ForEach([(3, "64"), (4, "80"), (6, "112"), (15, "All")], id: \.0) { preset in
                    let active = sceneManager.maxSubchunkY == preset.0
                    Button(preset.1) {
                        sceneManager.maxSubchunkY = preset.0
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(active ? Color.purple : Color.white.opacity(0.14))
                    .frame(minHeight: 38)
                    .hoverEffect(.highlight)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(width: 720)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 26))
    }
}
