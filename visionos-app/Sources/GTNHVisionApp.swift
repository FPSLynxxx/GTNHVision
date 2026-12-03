import SwiftUI

@main
struct GTNHVisionApp: App {
    @StateObject private var bridge = BridgeClient()
    @StateObject private var windowManager = SpatialWindowManager()
    @StateObject private var dashboardStore = CustomDashboardStore()
    @State private var immersionStyle: ImmersionStyle = .mixed

    var body: some Scene {
        // 1. Lightweight Apple HIG Liquid Glass launcher window (`UIWindowSceneSessionRoleApplication`)
        //    that immediately opens our Unbounded Mixed-Reality Space (zero volume bounding-box culling!).
        WindowGroup(id: "LauncherWindow") {
            SpaceLauncherView()
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
                .environmentObject(windowManager)
                .environmentObject(dashboardStore)
        }
        .windowStyle(.plain)
        .defaultSize(width: 440, height: 280)

        // 2. Unified Unbounded Mixed-Reality Tabletop + 1:1 Walk-Inside Space (360° zero-culling!)
        //    Defaults to `.mixed` Passthrough so your real room & 2D apps stay open beside you;
        //    switches live to `.progressive` when the user enables the Minecraft Sky Dome!
        ImmersiveSpace(id: "FullScaleSpace") {
            ImmersiveWorldView(immersionStyle: $immersionStyle)
                .environmentObject(bridge)
                .environmentObject(bridge.sceneManager)
                .environmentObject(bridge.profiler)
                .environmentObject(windowManager)
                .environmentObject(dashboardStore)
        }
        .immersionStyle(selection: $immersionStyle, in: .mixed, .progressive(0.0...1.0, initialAmount: 1.0))

        // 3. Legacy Volumetric Scene Restoration Shim (CRITICAL for in-place upgrades!):
        //    Prevents visionOS `AppSceneDelegate.findSceneListItem(..., role: .volumetric)` crash
        //    when restoring a persisted volumetric `TabletopVolume` session from older builds.
        WindowGroup(id: "TabletopVolume") {
            LegacyVolumetricRedirectView()
                .environmentObject(bridge.sceneManager)
        }
        .windowStyle(.volumetric)
        .defaultSize(width: 0.05, height: 0.05, depth: 0.05, in: .meters)

        // 4. Legacy 2D scene-restoration shims: prevents crash over older ControlPanel / InspectorWindow scenes.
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

/// Clean Apple HIG entry card: auto-opens the Unbounded Mixed-Reality Space on first launch,
/// and provides a 1-tap re-entry card if the user exits the space via Digital Crown or Controls.
private struct SpaceLauncherView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var hasAutoLaunched = false
    @State private var isOpening = false

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "cube.transparent.fill")
                    .font(.title2)
                    .foregroundStyle(Color.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text("GTNH Vision")
                        .font(.title3.bold())
                        .foregroundStyle(Color.white)
                    Text("Unbounded Mixed-Reality Tabletop & 1:1 Space")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
            }

            TextField("Bridge Host:Port", text: $bridge.hostAddress)
                .textFieldStyle(.roundedBorder)

            Button {
                enterMixedSpace()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "visionpro")
                    Text(isOpening ? "Opening Mixed Reality…" : "Enter GTNH Space")
                        .font(.headline)
                }
                .foregroundStyle(Color.white)
                .frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(Color.cyan)
            .disabled(isOpening)
            .hoverEffect(.highlight)
        }
        .padding(24)
        .frame(width: 420, height: 240)
        .background(Color.black.opacity(0.26))
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .onAppear {
            sceneManager.isTabletopOpen = true
            if !hasAutoLaunched && !sceneManager.isImmersiveOpen {
                hasAutoLaunched = true
                Task {
                    try? await Task.sleep(for: .milliseconds(180))
                    enterMixedSpace()
                }
            }
        }
        .onDisappear {
            sceneManager.isTabletopOpen = false
        }
    }

    private func enterMixedSpace() {
        guard !isOpening, !sceneManager.isImmersiveOpen else { return }
        isOpening = true
        Task {
            let res = await openImmersiveSpace(id: "FullScaleSpace")
            isOpening = false
            if case .opened = res {
                sceneManager.isImmersiveOpen = true
                dismissWindow(id: "LauncherWindow")
            }
        }
    }
}

private struct LegacyVolumetricRedirectView: View {
    @EnvironmentObject private var sceneManager: SceneManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .task {
                try? await Task.sleep(for: .milliseconds(120))
                if !sceneManager.isTabletopOpen && !sceneManager.isImmersiveOpen {
                    openWindow(id: "LauncherWindow")
                }
                dismissWindow(id: "TabletopVolume")
            }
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
                    openWindow(id: "LauncherWindow")
                }
                dismissWindow(id: sceneId)
            }
    }
}
