import SwiftUI

@main
struct GTNHVisionApp: App {
    @StateObject private var bridge = BridgeClient()
    @StateObject private var windowManager = SpatialWindowManager()
    @State private var immersionStyle: ImmersionStyle = .progressive(0.0...1.0, initialAmount: 1.0)

    var body: some Scene {
        // 1. 3D Tabletop Hologram Volume hosting our detached SpatialWindowManager
        WindowGroup(id: "TabletopVolume") {
            DioramaView()
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
                .environmentObject(windowManager)
                .volumeBaseplateVisibility(.visible)
        }
        .windowStyle(.volumetric)
        .defaultSize(width: 1.55, height: 1.05, depth: 1.35, in: .meters)
        .volumeWorldAlignment(.gravityAligned)

        // 2. 1:1 Scale ImmersiveSpace Fly-Through hosting the exact same SpatialWindowManager (360° unbounded!)
        ImmersiveSpace(id: "FullScaleSpace") {
            ImmersiveWorldView()
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
                .environmentObject(windowManager)
        }
        .immersionStyle(selection: $immersionStyle, in: .progressive(0.0...1.0, initialAmount: 1.0))
    }
}
