import SwiftUI

@main
struct GTNHVisionApp: App {
    @StateObject private var bridge = BridgeClient()
    @State private var immersionStyle: ImmersionStyle = .progressive(0.0...1.0, initialAmount: 1.0)

    var body: some Scene {
        // 1. Pure 3D Tabletop Hologram Volume (gravity-aligned, zero bulky attached menus)
        WindowGroup(id: "TabletopVolume") {
            DioramaView()
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
                .volumeBaseplateVisibility(.visible)
        }
        .windowStyle(.volumetric)
        .defaultSize(width: 1.25, height: 0.95, depth: 1.25, in: .meters)
        .volumeWorldAlignment(.gravityAligned)

        // 2. Independently Movable Detached GTNH Bridge & Controls Window
        WindowGroup(id: "ControlPanel") {
            ControlPanelView()
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
        }
        .windowStyle(.plain)
        .windowResizability(.contentSize)

        // 3. 1:1 Scale ImmersiveSpace Fly-Through
        ImmersiveSpace(id: "FullScaleSpace") {
            ImmersiveWorldView()
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
        }
        .immersionStyle(selection: $immersionStyle, in: .progressive(0.0...1.0, initialAmount: 1.0))
    }
}
