import SwiftUI

@main
struct GTNHVisionApp: App {
    @StateObject private var bridge: BridgeClient
    @StateObject private var wm: WMStore
    @StateObject private var dashboardStore: CustomDashboardStore
    @State private var immersionStyle: ImmersionStyle = .progressive(0.0...1.0, initialAmount: 1.0)

    init() {
        WMRig.registerSpatialGestureComponents()
        let b = BridgeClient()
        let w = WMStore()
        let d = CustomDashboardStore()
        _bridge = StateObject(wrappedValue: b)
        _wm = StateObject(wrappedValue: w)
        _dashboardStore = StateObject(wrappedValue: d)
        if HeadsetE2EDriver.isEnabled {
            Task { @MainActor in
                HeadsetE2EDriver.shared.startIfEnabled(
                    bridge: b,
                    sceneManager: b.sceneManager,
                    wm: w,
                    dashboardStore: d
                )
            }
        }
    }

    var body: some Scene {
        // 1. Primary Shared-Space Tabletop Volume (`UIWindowSceneSessionRoleVolumetricApplication`):
        //    Lives in visionOS Shared Space so your other Vision Pro apps (Mac Virtual Display, Safari, Discord)
        //    stay open right alongside your GTNH base!
        WindowGroup(id: "TabletopVolume") {
            DioramaView()
                .volumeBaseplateVisibility(.hidden)
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
                .environmentObject(wm)
                .environmentObject(dashboardStore)
        }
        .windowStyle(.volumetric)
        .defaultSize(width: 1.64, height: 1.08, depth: 1.00, in: .meters)

        // 2. Native visionOS (XROS) 2D Main Settings & Control Hub (`WindowGroup(id: "ControlHub")`):
        //    Uses authentic visionOS system glass, leading + bottom ornaments, and room-scale placement.
        //    Everything spawned from it (WAILA, Alerts, Custom GUIs, Environment, unlimited pop-outs)
        //    lives in `WMStore` / `WMRig`!
        WindowGroup(id: "ControlHub") {
            WMControlHubView()
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
                .environmentObject(wm)
                .environmentObject(dashboardStore)
                .onAppear {
                    bridge.sceneManager.controlHubDidAppear()
                }
                .onDisappear {
                    bridge.sceneManager.controlHubDidDisappear()
                }
        }
        .defaultWindowPlacement { _, context in
            WMControlHubPlacement.placement(in: context)
        }
        .windowResizability(.contentMinSize)

        // 3. Explicit Full-Space 1:1 Walk-Inside & 360° Sky Dome (`ImmersiveSpace`):
        ImmersiveSpace(id: "FullScaleSpace") {
            ImmersiveWorldView(immersionStyle: $immersionStyle)
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
                .environmentObject(wm)
                .environmentObject(dashboardStore)
        }
        .immersionStyle(selection: $immersionStyle, in: .progressive(0.0...1.0, initialAmount: 1.0), .full, .mixed)
        .upperLimbVisibility(.visible)

        // 4. Legacy 2D scene-restoration shims: prevents visionOS `AppSceneDelegate.findSceneListItem` crash
        //    when upgrading in-place over older builds that persisted legacy scene IDs.
        WindowGroup(id: "CompanionWindow") {
            LegacySceneRedirectView(sceneId: "CompanionWindow", openControlHub: true)
                .environmentObject(bridge.sceneManager)
        }
        .windowStyle(.plain)
        .defaultSize(width: 10, height: 10)

        WindowGroup(id: "LauncherWindow") {
            LegacySceneRedirectView(sceneId: "LauncherWindow")
                .environmentObject(bridge.sceneManager)
        }
        .windowStyle(.plain)
        .defaultSize(width: 10, height: 10)

        WindowGroup(id: "ControlPanel") {
            LegacySceneRedirectView(sceneId: "ControlPanel", openControlHub: true)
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
    var openControlHub: Bool = false
    @EnvironmentObject private var sceneManager: SceneManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .task {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                if !sceneManager.isTabletopOpen
                    && !sceneManager.isImmersiveOpen
                    && !sceneManager.isTabletopOpenRequested {
                    sceneManager.markTabletopOpenRequested()
                    openWindow(id: "TabletopVolume")
                }
                if openControlHub && !sceneManager.isCompanionWindowOpen && !sceneManager.isControlHubOpenRequested {
                    sceneManager.markControlHubOpenRequested()
                    openWindow(id: "ControlHub")
                }
                dismissWindow(id: sceneId)
            }
    }
}
