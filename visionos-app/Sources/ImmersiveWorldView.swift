import SwiftUI
import RealityKit
import simd

struct ImmersiveWorldView: View {
    @EnvironmentObject private var bridge: BridgeClient

    private let immersiveContainer = Entity()

    var body: some View {
        RealityView { content in
            immersiveContainer.name = "FullScaleContainer"
            // 1:1 scale (1 Minecraft block = 1.0 meter), slightly lowered so player stands on floor
            immersiveContainer.transform = Transform(
                scale: SIMD3<Float>(repeating: 1.0),
                rotation: simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0)),
                translation: SIMD3<Float>(0, -1.6, -4.0)
            )
            immersiveContainer.addChild(bridge.sceneManager.worldRoot)
            content.add(immersiveContainer)
        }
        .persistentSystemOverlays(.hidden)
    }
}
