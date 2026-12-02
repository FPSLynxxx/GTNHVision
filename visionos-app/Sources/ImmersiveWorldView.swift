import SwiftUI
import RealityKit
import simd

struct ImmersiveWorldView: View {
    @EnvironmentObject private var bridge: BridgeClient

    var body: some View {
        RealityView { content in
            let container = bridge.sceneManager.immersiveContainer
            // 1:1 scale (1 Minecraft block = 1.0 meter), slightly lowered so player stands on floor
            container.transform = Transform(
                scale: SIMD3<Float>(repeating: 1.0),
                rotation: simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0)),
                translation: SIMD3<Float>(0, -1.6, -4.0)
            )
            bridge.sceneManager.attachToImmersive()
            if container.parent == nil {
                content.add(container)
            }
            // Add a warm sun directional light so 1:1 immersive mode is bright and crisp
            let sun = DirectionalLight()
            sun.light.intensity = 2200
            sun.light.color = .white
            sun.look(at: SIMD3<Float>(0, 0, 0), from: SIMD3<Float>(8, 16, 10), relativeTo: nil)
            content.add(sun)
        }
        .onDisappear {
            bridge.sceneManager.attachToDiorama()
        }
        .persistentSystemOverlays(.hidden)
    }
}
