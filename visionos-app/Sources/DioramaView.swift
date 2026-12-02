import SwiftUI
import RealityKit
import simd

struct DioramaView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var profiler: PerfProfiler
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    @State private var dioramaScale: Float = 0.0068 // Fits 7x7 chunks (even rotated 45 deg) cleanly inside 1.25m volume
    @State private var yawRadians: Float = 0.45     // Strictly yaw-only: always level with horizon
    @State private var dragStartYaw: Float = 0.45
    @State private var pinchStartScale: Float = 0.0068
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
        .simultaneousGesture(
            DragGesture()
                .onChanged { value in
                    // Yaw-only horizontal rotation keeps the base 100% level with the horizon
                    yawRadians = dragStartYaw + Float(value.translation.width) * 0.008
                }
                .onEnded { _ in
                    dragStartYaw = yawRadians
                }
        )
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { value in
                    let next = pinchStartScale * Float(value.magnification)
                    dioramaScale = min(max(next, 0.003), 0.10)
                }
                .onEnded { _ in
                    pinchStartScale = dioramaScale
                }
        )
        // Top-front compact Perf HUD (never touches the bottomFront system grab bar)
        .ornament(attachmentAnchor: .scene(.topFront), contentAlignment: .bottom) {
            if showPerfHud {
                perfOverlayCard
                    .padding(.bottom, 14)
            }
        }
        // Left-side detached Liquid Glass sidebar — leaves bottomFront 100% clear for visionOS window grab/move bar!
        .ornament(attachmentAnchor: .scene(.leadingFront), contentAlignment: .trailing) {
            controlSidebarPanel
                .padding(.trailing, 28)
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
            HStack(spacing: 6) {
                Circle()
                    .fill(bridge.isConnected ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                Text(bridge.worldName)
                    .font(.subheadline.bold())
            }
            Divider().frame(height: 18)
            Text(String(format: "%.0f fps · %.1fms", profiler.fps, profiler.avgFrameMs))
            Text(String(format: "%.0f MB", profiler.rssMB))
            Text("\(sceneManager.activeEntitiesCount) meshes · \(sceneManager.activeTriangles / 1000)k tris")
            if let t = bridge.telemetry {
                Text(String(format: "%.1f TPS", t.tps))
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(Color.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .glassBackgroundEffect(in: Capsule())
    }

    private var controlSidebarPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Section 1: Bridge Connection
            VStack(alignment: .leading, spacing: 8) {
                Text("GTNH Bridge")
                    .font(.caption.bold())
                    .foregroundStyle(Color.secondary)

                TextField("Host:Port", text: $bridge.hostAddress)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)

                HStack(spacing: 8) {
                    Button {
                        if bridge.isConnected {
                            bridge.disconnect()
                        } else {
                            bridge.connect()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: bridge.isConnected ? "bolt.slash.fill" : "bolt.fill")
                            Text(bridge.isConnected ? "Disconnect" : "Connect")
                                .font(.subheadline.bold())
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(bridge.isConnected ? Color.red : Color.blue)
                    .hoverEffect(.highlight)
                }
            }

            Divider()

            // Section 2: View Mode & Reset
            HStack(spacing: 8) {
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
                    HStack(spacing: 6) {
                        Image(systemName: isImmersiveOpen ? "arrow.down.right.and.arrow.up.left" : "visionpro")
                        Text(isImmersiveOpen ? "Exit 1:1" : "1:1 Space")
                            .font(.subheadline.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .tint(isImmersiveOpen ? Color.orange : Color.indigo)
                .hoverEffect(.highlight)

                Button {
                    showPerfHud.toggle()
                } label: {
                    Image(systemName: "chart.bar.xaxis")
                        .foregroundStyle(Color.white)
                        .frame(width: 44, height: 40)
                }
                .buttonStyle(.bordered)
                .hoverEffect(.highlight)
            }

            Divider()

            // Section 3: X-Ray Infrastructure Filters (2x2 clean grid with full text labels)
            VStack(alignment: .leading, spacing: 8) {
                Text("X-Ray Filter")
                    .font(.caption.bold())
                    .foregroundStyle(Color.secondary)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(XRayFilter.allCases) { filter in
                        let isSelected = sceneManager.xrayFilter == filter
                        Button {
                            sceneManager.xrayFilter = filter
                        } label: {
                            Text(filter.rawValue)
                                .font(.subheadline.weight(isSelected ? .bold : .medium))
                                .foregroundStyle(Color.white)
                                .lineLimit(1)
                                .fixedSize()
                                .frame(maxWidth: .infinity, minHeight: 38)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(isSelected ? Color.blue : Color.gray.opacity(0.35))
                        .hoverEffect(.highlight)
                    }
                }
            }

            Divider()

            // Section 4: Y-Level Slicer (- / + Steppers & Presets)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Y-Slice")
                        .font(.caption.bold())
                        .foregroundStyle(Color.secondary)
                    Spacer()
                    Text("Y ≤ \((sceneManager.maxSubchunkY + 1) * 16)")
                        .font(.subheadline.monospacedDigit().bold())
                        .foregroundStyle(Color.white)
                }

                HStack(spacing: 8) {
                    Button {
                        sceneManager.maxSubchunkY = max(0, sceneManager.maxSubchunkY - 1)
                    } label: {
                        Text("−16")
                            .font(.subheadline.bold())
                            .foregroundStyle(Color.white)
                            .frame(maxWidth: .infinity, minHeight: 38)
                    }
                    .buttonStyle(.bordered)
                    .hoverEffect(.highlight)

                    Button {
                        sceneManager.maxSubchunkY = min(15, sceneManager.maxSubchunkY + 1)
                    } label: {
                        Text("+16")
                            .font(.subheadline.bold())
                            .foregroundStyle(Color.white)
                            .frame(maxWidth: .infinity, minHeight: 38)
                    }
                    .buttonStyle(.bordered)
                    .hoverEffect(.highlight)
                }

                HStack(spacing: 6) {
                    ForEach([(3, "64"), (4, "80"), (6, "112"), (15, "All")], id: \.0) { preset in
                        let active = sceneManager.maxSubchunkY == preset.0
                        Button {
                            sceneManager.maxSubchunkY = preset.0
                        } label: {
                            Text(preset.1)
                                .font(.caption.bold())
                                .foregroundStyle(Color.white)
                                .lineLimit(1)
                                .fixedSize()
                                .frame(maxWidth: .infinity, minHeight: 34)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(active ? Color.purple : Color.gray.opacity(0.35))
                        .hoverEffect(.highlight)
                    }
                }

                Button {
                    dioramaScale = 0.0068
                    pinchStartScale = 0.0068
                    yawRadians = 0.45
                    dragStartYaw = 0.45
                } label: {
                    Text("Reset View")
                        .font(.subheadline.bold())
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.bordered)
                .hoverEffect(.highlight)
            }
        }
        .padding(16)
        .frame(width: 252)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 24))
    }
}
