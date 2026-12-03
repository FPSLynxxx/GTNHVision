import SwiftUI

/// VR-first GTNH Controls panel designed to Apple visionOS HIG ergonomics:
/// 44–48pt capsule targets, generous spacing, head-relative 1:1 fly controls, and crisp visual hierarchy.
struct ControlPanelView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var profiler: PerfProfiler
    @EnvironmentObject private var windowManager: SpatialWindowManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerRow
                bridgeSection
                Divider().overlay(Color.white.opacity(0.14))
                spaceAndAlertsSection
                if sceneManager.isImmersiveOpen && !sceneManager.isMixedTabletopMode {
                    flyNavigationSection
                }
                Divider().overlay(Color.white.opacity(0.14))
                lightingSection
                Divider().overlay(Color.white.opacity(0.14))
                xraySection
                Divider().overlay(Color.white.opacity(0.14))
                ySliceSection
                footerRow
            }
            .padding(16)
        }
    }

    private var headerRow: some View {
        HStack {
            HStack(spacing: 8) {
                Circle()
                    .fill(bridge.isConnected ? Color.green : Color.orange)
                    .frame(width: 10, height: 10)
                Text(bridge.dimensionName)
                    .font(.subheadline.bold())
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
            }
            Spacer()
            Text(String(format: "%.0f fps · %.0f MB", profiler.fps, profiler.rssMB))
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.secondary)
        }
    }

    private var bridgeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("GTNH Bridge")
                .font(.caption.bold())
                .foregroundStyle(Color.secondary)

            TextField("Host:Port", text: $bridge.hostAddress)
                .textFieldStyle(.roundedBorder)

            Button {
                if bridge.isConnected {
                    bridge.disconnect()
                } else {
                    bridge.connect()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: bridge.isConnected ? "bolt.slash.fill" : "bolt.fill")
                    Text(bridge.isConnected ? "Disconnect" : "Connect")
                        .font(.subheadline.bold())
                        .lineLimit(1)
                        .fixedSize()
                }
                .foregroundStyle(Color.white)
                .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(bridge.isConnected ? Color.red : Color.blue)
            .hoverEffect(.highlight)
        }
    }

    private var spaceAndAlertsSection: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    if let toggle = sceneManager.onToggleTabletopFullScale {
                        toggle()
                    } else {
                        toggleSpace()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: sceneManager.isMixedTabletopMode ? "visionpro" : "arrow.down.right.and.arrow.up.left")
                        Text(sceneManager.isMixedTabletopMode ? "1:1 Inside" : "Tabletop")
                            .font(.subheadline.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity, minHeight: 46)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.isMixedTabletopMode ? Color.indigo : Color.orange)
                .hoverEffect(.highlight)

                Button {
                    sceneManager.usePassthrough.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: sceneManager.usePassthrough ? "camera.viewfinder" : "sun.horizon.fill")
                        Text(sceneManager.usePassthrough ? "Passthrough" : "Sky Dome")
                            .font(.caption.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 46)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.usePassthrough ? Color.teal : Color.blue)
                .hoverEffect(.highlight)
                .help("Toggle real-world Mixed Reality Passthrough vs. Minecraft Sky Dome")

                Button {
                    windowManager.toggle(.alerts)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: sceneManager.alertBeacons.isEmpty ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                        if !sceneManager.alertBeacons.isEmpty {
                            Text("\(sceneManager.alertBeacons.count)")
                                .font(.subheadline.bold())
                        }
                    }
                    .foregroundStyle(sceneManager.alertBeacons.isEmpty ? Color.green : Color.orange)
                    .padding(.horizontal, 10)
                    .frame(minWidth: 50, minHeight: 46)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .hoverEffect(.highlight)
            }
        }
    }

    private var flyNavigationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("1:1 Gaze-Relative Fly")
                    .font(.caption.bold())
                    .foregroundStyle(Color.secondary)
                Spacer()
                Button {
                    sceneManager.snapImmersiveToPlayer()
                } label: {
                    Text("Snap Player")
                        .font(.caption.bold())
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(Color.cyan)
                .hoverEffect(.highlight)
            }

            HStack(spacing: 8) {
                flyButton("◀ L") { sceneManager.moveImmersiveHeadRelative(forward: 0, right: -3.5, up: 0) }
                flyButton("▲ Fwd") { sceneManager.moveImmersiveHeadRelative(forward: 3.5, right: 0, up: 0) }
                flyButton("▼ Back") { sceneManager.moveImmersiveHeadRelative(forward: -3.5, right: 0, up: 0) }
                flyButton("R ▶") { sceneManager.moveImmersiveHeadRelative(forward: 0, right: 3.5, up: 0) }
            }
            HStack(spacing: 8) {
                flyButton("⬆ Up +2.5m") { sceneManager.moveImmersiveHeadRelative(forward: 0, right: 0, up: 2.5) }
                flyButton("⬇ Down −2.5m") { sceneManager.moveImmersiveHeadRelative(forward: 0, right: 0, up: -2.5) }
            }
        }
    }

    private func flyButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.bold())
                .foregroundStyle(Color.white)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .hoverEffect(.highlight)
    }

    private var lightingSection: some View {
        let shadowsOn = sceneManager.isImmersiveOpen
            ? sceneManager.immersiveShadowsEnabled
            : sceneManager.tabletopShadowsEnabled
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Lighting & Sky")
                    .font(.caption.bold())
                    .foregroundStyle(Color.secondary)
                Spacer()
                Button {
                    if sceneManager.isImmersiveOpen {
                        sceneManager.immersiveShadowsEnabled.toggle()
                    } else {
                        sceneManager.tabletopShadowsEnabled.toggle()
                    }
                } label: {
                    Text(shadowsOn ? "Shadows: On" : "Shadows: Off")
                        .font(.caption.bold())
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(shadowsOn ? Color.teal : Color.gray.opacity(0.35))
                .hoverEffect(.highlight)
            }

            HStack(spacing: 8) {
                ForEach(TimeOfDay.allCases) { tod in
                    let active = sceneManager.timeOfDay == tod
                    Button {
                        sceneManager.timeOfDay = tod
                    } label: {
                        Text(tod.rawValue)
                            .font(.subheadline.bold())
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .fixedSize()
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(active ? Color.orange : Color.gray.opacity(0.35))
                    .hoverEffect(.highlight)
                }
            }
        }
    }

    private var xraySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("X-Ray Filter")
                .font(.caption.bold())
                .foregroundStyle(Color.secondary)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(XRayFilter.allCases) { filter in
                    let isSelected = sceneManager.xrayFilter == filter
                    Button {
                        sceneManager.xrayFilter = filter
                    } label: {
                        Text(filter.rawValue)
                            .font(.subheadline.weight(isSelected ? .bold : .medium))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .fixedSize()
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(isSelected ? Color.blue : Color.gray.opacity(0.35))
                    .hoverEffect(.highlight)
                }
            }
        }
    }

    private var ySliceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Y-Slice")
                    .font(.caption.bold())
                    .foregroundStyle(Color.secondary)
                Spacer()
                Text("Y ≤ \((sceneManager.maxSubchunkY + 1) * 16)")
                    .font(.subheadline.monospacedDigit().bold())
                    .foregroundStyle(Color.white)
            }

            HStack(spacing: 10) {
                Button {
                    sceneManager.maxSubchunkY = max(0, sceneManager.maxSubchunkY - 1)
                } label: {
                    Text("−16")
                        .font(.subheadline.bold())
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .hoverEffect(.highlight)

                Button {
                    sceneManager.maxSubchunkY = min(15, sceneManager.maxSubchunkY + 1)
                } label: {
                    Text("+16")
                        .font(.subheadline.bold())
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .hoverEffect(.highlight)
            }

            HStack(spacing: 8) {
                ForEach([(3, "64"), (4, "80"), (6, "112"), (15, "All")], id: \.0) { preset in
                    let active = sceneManager.maxSubchunkY == preset.0
                    Button {
                        sceneManager.maxSubchunkY = preset.0
                    } label: {
                        Text(preset.1)
                            .font(.caption.bold())
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .fixedSize()
                            .frame(maxWidth: .infinity, minHeight: 42)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(active ? Color.purple : Color.gray.opacity(0.35))
                    .hoverEffect(.highlight)
                }
            }

            if sceneManager.isMixedTabletopMode {
                Button {
                    if let reset = sceneManager.onResetMixedTabletop {
                        reset()
                    } else {
                        sceneManager.resetDioramaView()
                    }
                } label: {
                    Text("Reset Tabletop Position")
                        .font(.subheadline.bold())
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .hoverEffect(.highlight)
            }
        }
    }

    private var footerRow: some View {
        HStack {
            Text("\(sceneManager.activeEntitiesCount) meshes · \(sceneManager.activeTriangles / 1000)k tris")
            Spacer()
            Text(String(format: "%.1f TPS · %.0f ms", bridge.tpsDisplay, bridge.msptDisplay))
                .foregroundStyle(bridge.tpsDisplay < 16.0 ? Color.orange : Color.green)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(Color.secondary)
    }

    private func toggleSpace() {
        Task {
            if sceneManager.isImmersiveOpen {
                if !sceneManager.isTabletopOpen {
                    sceneManager.isTabletopOpen = true
                    openWindow(id: "LauncherWindow")
                }
                await dismissImmersiveSpace()
                sceneManager.isImmersiveOpen = false
                sceneManager.attachToDiorama()
            } else {
                let res = await openImmersiveSpace(id: "FullScaleSpace")
                if case .opened = res {
                    sceneManager.isImmersiveOpen = true
                    bridge.sendCameraFocus(
                        dim: 0, x: 0, y: 8, z: 0,
                        immersive: true, nearRadius: 8, dhEnabled: true
                    )
                    dismissWindow(id: "LauncherWindow")
                    sceneManager.isTabletopOpen = false
                }
            }
        }
    }
}
