import SwiftUI
import RealityKit
import simd

struct ImmersiveWorldView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var profiler: PerfProfiler

    @State private var frameSub: EventSubscription?

    var body: some View {
        RealityView { content in
            let container = sceneManager.immersiveContainer
            // 1:1 scale (1 Minecraft block = 1.0 meter), strictly level with horizon (identity rotation)
            container.transform = Transform(
                scale: SIMD3<Float>(repeating: 1.0),
                rotation: simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0)),
                translation: SIMD3<Float>(0, -1.6, -4.0)
            )
            sceneManager.attachToImmersive()
            // Always detach from any previous torn-down ImmersiveSpace scene before adding to the new one!
            container.removeFromParent()
            content.add(container)

            let sun = DirectionalLight()
            sun.light.intensity = 2200
            sun.light.color = .white
            sun.look(at: SIMD3<Float>(0, 0, 0), from: SIMD3<Float>(8, 16, 10), relativeTo: nil)
            content.add(sun)

            frameSub = content.subscribe(to: SceneEvents.Update.self) { event in
                profiler.recordFrame(
                    deltaTime: event.deltaTime,
                    activeMeshes: sceneManager.activeEntitiesCount,
                    activeTriangles: sceneManager.activeTriangles,
                    pendingMeshes: sceneManager.pendingMeshCount,
                    isImmersive: true,
                    xrayFilter: sceneManager.xrayFilter.rawValue,
                    maxY: (sceneManager.maxSubchunkY + 1) * 16
                )
            }
        }
        .onDisappear {
            frameSub?.cancel()
            frameSub = nil
            sceneManager.immersiveContainer.removeFromParent()
            sceneManager.isImmersiveOpen = false
            sceneManager.attachToDiorama()
        }
        .persistentSystemOverlays(.hidden)
    }
}
