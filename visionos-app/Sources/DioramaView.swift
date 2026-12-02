import SwiftUI
import RealityKit
import simd

struct DioramaView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    @State private var dioramaScale: Float = 0.009 // Fits 7x7 chunks (~112 blocks) cleanly inside 1.1m volumetric box
    @State private var yawRadians: Float = 0.45
    @State private var pitchRadians: Float = 0.25
    @State private var dragStartYaw: Float = 0.45
    @State private var dragStartPitch: Float = 0.25
    @State private var pinchStartScale: Float = 0.009
    @State private var isImmersiveOpen: Bool = false
    @State private var showPerfHud: Bool = true

    var body: some View {
        RealityView { content in
            bridge.sceneManager.attachToDiorama()
            if bridge.sceneManager.dioramaContainer.parent == nil {
                content.add(bridge.sceneManager.dioramaContainer)
            }
            updateDioramaTransform()
        } update: { _ in
            if !isImmersiveOpen {
                bridge.sceneManager.attachToDiorama()
            }
            updateDioramaTransform()
        }
        .gesture(
            DragGesture()
                .onChanged { value in
                    yawRadians = dragStartYaw + Float(value.translation.width) * 0.008
                    pitchRadians = min(max(dragStartPitch + Float(value.translation.height) * 0.006, -0.6), 1.1)
                }
                .onEnded { _ in
                    dragStartYaw = yawRadians
                    dragStartPitch = pitchRadians
                }
        )
        .gesture(
            MagnifyGesture()
                .onChanged { value in
                    let next = pinchStartScale * Float(value.magnification)
                    dioramaScale = min(max(next, 0.006), 0.12)
                }
                .onEnded { _ in
                    pinchStartScale = dioramaScale
                }
        )
        .ornament(attachmentAnchor: .scene(.topLeading), contentAlignment: .bottomLeading) {
            if showPerfHud {
                perfOverlayCard
            }
        }
        .ornament(attachmentAnchor: .scene(.bottom), contentAlignment: .top) {
            controlOrnamentBar
                .padding(.top, 18)
        }
    }

    private func updateDioramaTransform() {
        let rotY = simd_quatf(angle: yawRadians, axis: SIMD3<Float>(0, 1, 0))
        let rotX = simd_quatf(angle: pitchRadians, axis: SIMD3<Float>(1, 0, 0))
        bridge.sceneManager.dioramaContainer.transform = Transform(
            scale: SIMD3<Float>(repeating: dioramaScale),
            rotation: rotX * rotY,
            translation: SIMD3<Float>(0, -0.05, 0)
        )
    }

    private var perfOverlayCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle()
                    .fill(bridge.isConnected ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                Text(bridge.worldName)
                    .font(.headline)
            }
            Text(bridge.statusText)
                .font(.caption)
                .foregroundStyle(Color.secondary)
            HStack(spacing: 12) {
                Label("\(sceneManager.activeEntitiesCount) meshes", systemImage: "cube")
                Label("\(sceneManager.activeTriangles / 1000)k tris", systemImage: "triangle")
                if let t = bridge.telemetry {
                    Label(String(format: "%.1f TPS", t.tps), systemImage: "gauge.high")
                }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(Color.primary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 20))
    }

    private var controlOrnamentBar: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                TextField("Bridge Host:Port", text: $bridge.hostAddress)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 210)

                Button {
                    if bridge.isConnected {
                        bridge.disconnect()
                    } else {
                        bridge.connect()
                    }
                } label: {
                    Label(bridge.isConnected ? "Disconnect" : "Connect",
                          systemImage: bridge.isConnected ? "bolt.slash.fill" : "bolt.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(bridge.isConnected ? Color.red : Color.blue)
                .frame(minHeight: 48)
                .hoverEffect(.highlight)

                Divider().frame(height: 28)

                // X-Ray infrastructure layer filters (directly observes sceneManager)
                ForEach(XRayFilter.allCases) { filter in
                    let isSelected = sceneManager.xrayFilter == filter
                    Button {
                        sceneManager.xrayFilter = filter
                    } label: {
                        Text(filter.rawValue)
                            .font(.subheadline.weight(isSelected ? .bold : .regular))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isSelected ? Color.cyan : Color.white.opacity(0.14))
                    .foregroundStyle(isSelected ? Color.black : Color.primary)
                    .hoverEffect(.highlight)
                }

                Divider().frame(height: 28)

                Button {
                    Task {
                        if isImmersiveOpen {
                            await dismissImmersiveSpace()
                            isImmersiveOpen = false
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
                }
                .buttonStyle(.bordered)
                .frame(minHeight: 48)
                .hoverEffect(.highlight)

                Button {
                    showPerfHud.toggle()
                } label: {
                    Image(systemName: "chart.bar.xaxis")
                }
                .frame(width: 48, height: 48)
                .contentShape(Circle())
                .hoverEffect(.highlight)
            }

            HStack(spacing: 12) {
                Text("Y-Slice")
                    .font(.caption.bold())
                    .foregroundStyle(Color.secondary)

                Button {
                    sceneManager.maxSubchunkY = max(0, sceneManager.maxSubchunkY - 1)
                } label: {
                    Image(systemName: "minus")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.bordered)
                .contentShape(Circle())
                .hoverEffect(.highlight)

                Text("Y ≤ \((sceneManager.maxSubchunkY + 1) * 16)")
                    .font(.subheadline.monospacedDigit().bold())
                    .frame(width: 78, alignment: .center)

                Button {
                    sceneManager.maxSubchunkY = min(15, sceneManager.maxSubchunkY + 1)
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.bordered)
                .contentShape(Circle())
                .hoverEffect(.highlight)

                Divider().frame(height: 24)

                ForEach([(3, "≤64"), (4, "≤80"), (6, "≤112"), (15, "Full")], id: \.0) { preset in
                    let active = sceneManager.maxSubchunkY == preset.0
                    Button(preset.1) {
                        sceneManager.maxSubchunkY = preset.0
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(active ? Color.indigo : Color.white.opacity(0.14))
                    .frame(minHeight: 44)
                    .hoverEffect(.highlight)
                }

                Divider().frame(height: 24)

                Button("Reset View") {
                    dioramaScale = 0.009
                    pinchStartScale = 0.009
                    yawRadians = 0.45
                    dragStartYaw = 0.45
                    pitchRadians = 0.25
                    dragStartPitch = 0.25
                }
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
                .hoverEffect(.highlight)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .glassBackgroundEffect(in: Capsule())
    }
}
