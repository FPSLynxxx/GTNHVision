import SwiftUI

@main
struct GTNHVisionApp: App {
    @StateObject private var bridge = BridgeClient()
    @StateObject private var windowManager = SpatialWindowManager()
    @StateObject private var dashboardStore = CustomDashboardStore()
    @State private var immersionStyle: ImmersionStyle = .mixed

    var body: some Scene {
        // 1. Primary Shared-Space Tabletop Volume (`UIWindowSceneSessionRoleVolumetricApplication`):
        //    Lives in the visionOS Shared Space so ALL your other Vision Pro apps (Safari, Discord,
        //    Mac Virtual Display, Music, etc.) stay open and usable right alongside your GTNH base!
        //    Uses an enlarged 2.80m x 1.90m x 2.80m render volume centered on the player, with the
        //    Tabletop bar & grab handle mounted behind and above so the full sphere stays unobstructed.
        WindowGroup(id: "TabletopVolume") {
            DioramaView()
                .volumeBaseplateVisibility(.hidden)
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
                .environmentObject(windowManager)
                .environmentObject(dashboardStore)
        }
        .windowStyle(.volumetric)
        .defaultSize(width: 2.80, height: 1.90, depth: 2.80, in: .meters)

        // 2. Detachable 2D Companion Side-Window (`WindowGroup(id: "CompanionWindow")`):
        //    Park directly beside your Virtual Monitor's left or right bezel in Shared Space for hands-free
        //    live WAILA (crosshair-synced), Machine Alerts, Environment/Clock, and Custom Power GUIs!
        WindowGroup(id: "CompanionWindow") {
            CompanionWindowView()
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
                .environmentObject(windowManager)
                .environmentObject(dashboardStore)
        }
        .windowStyle(.plain)
        .defaultSize(width: 460, height: 680)

        // 3. Explicit Full-Space 1:1 Walk-Inside & 360° Sky Dome (`ImmersiveSpace`):
        //    Opens ONLY when the user explicitly taps "Enter 1:1 Space" (note: visionOS hides other apps
        //    while any ImmersiveSpace is open; tapping "Exit to Tabletop" returns immediately to Shared Space!).
        ImmersiveSpace(id: "FullScaleSpace") {
            ImmersiveWorldView(immersionStyle: $immersionStyle)
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
                .environmentObject(windowManager)
                .environmentObject(dashboardStore)
        }
        .immersionStyle(selection: $immersionStyle, in: .mixed, .progressive(0.0...1.0, initialAmount: 1.0))

        // 3. Legacy 2D scene-restoration shims: prevents visionOS `AppSceneDelegate.findSceneListItem` crash
        //    when upgrading in-place over older builds that persisted `LauncherWindow`, `ControlPanel`, or `InspectorWindow`.
        WindowGroup(id: "LauncherWindow") {
            LegacySceneRedirectView(sceneId: "LauncherWindow")
                .environmentObject(bridge.sceneManager)
        }
        .windowStyle(.plain)
        .defaultSize(width: 10, height: 10)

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

@MainActor
private enum LegacyRedirectCoordinator {
    static var hasRequestedTabletopOpen: Bool = false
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
                try? await Task.sleep(for: .milliseconds(120))
                if !sceneManager.isTabletopOpen
                    && !sceneManager.isImmersiveOpen
                    && !LegacyRedirectCoordinator.hasRequestedTabletopOpen {
                    LegacyRedirectCoordinator.hasRequestedTabletopOpen = true
                    openWindow(id: "TabletopVolume")
                }
                dismissWindow(id: sceneId)
            }
    }
}
