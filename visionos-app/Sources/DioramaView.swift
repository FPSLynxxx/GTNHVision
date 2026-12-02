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
    @State private var didOpenControls: Bool = false

    var body: some View {
        RealityView { content in
            sceneManager.attachToDiorama()
            if sceneManager.dioramaContainer.parent == nil {
                content.add(sceneManager.dioramaContainer)
            }
            updateDioramaTransform()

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
        }
        .onAppear {
            if !didOpenControls {
                didOpenControls = true
                openWindow(id: "ControlPanel")
            }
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
                        openWindow(id: "ControlPanel")
                    } label: {
                        Text("Controls")
                            .font(.caption.bold())
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 30)
                    }
                    .buttonStyle(.bordered)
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
}
