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
        // Roomier Tabletop volume (2.00m x 1.35m x 1.85m) so you can pull the base close and pan freely without edge clipping
        .defaultSize(width: 2.00, height: 1.35, depth: 1.85, in: .meters)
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

        // 3. Legacy 2D scene-restoration shims: prevents visionOS AppSceneDelegate.findSceneListItem crash
        //    when upgrading in-place over an older build that had persisted ControlPanel / InspectorWindow scenes.
        WindowGroup(id: "ControlPanel") {
            LegacySceneRedirectView(sceneId: "ControlPanel")
                .environmentObject(bridge.sceneManager)
        }
        .windowStyle(.plain)
        .defaultSize(width: 10, height: 10)

        WindowGroup(id: "InspectorWindow") {
            LegacySceneRedirectView(sceneId: "InspectorWindow")
                .environmentObject(bridge.sceneManager)
        }
        .windowStyle(.plain)
        .defaultSize(width: 10, height: 10)
    }
}

private struct LegacySceneRedirectView: View {
    let sceneId: String
    @EnvironmentObject private var sceneManager: SceneManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .task {
                try? await Task.sleep(for: .milliseconds(150))
                if !sceneManager.isTabletopOpen && !sceneManager.isImmersiveOpen {
                    openWindow(id: "TabletopVolume")
                }
                dismissWindow(id: sceneId)
            }
    }
}
