import SwiftUI

@main
struct GTNHVisionApp: App {
    @StateObject private var bridge = BridgeClient()
    @State private var immersionStyle: ImmersionStyle = .progressive(0.0...1.0, initialAmount: 1.0)

    var body: some Scene {
        WindowGroup {
            DioramaView()
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
                .volumeBaseplateVisibility(.visible)
        }
        .windowStyle(.volumetric)
        .defaultSize(width: 1.25, height: 0.95, depth: 1.25, in: .meters)
        .volumeWorldAlignment(.gravityAligned)

        ImmersiveSpace(id: "FullScaleSpace") {
            ImmersiveWorldView()
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
        }
        .immersionStyle(selection: $immersionStyle, in: .progressive(0.0...1.0, initialAmount: 1.0))
    }
}
