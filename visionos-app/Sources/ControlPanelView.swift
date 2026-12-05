import SwiftUI

/// VR-first GTNH Controls panel designed to Apple visionOS HIG ergonomics:
/// 44–48pt capsule targets, generous spacing, head-relative 1:1 fly controls, and crisp visual hierarchy.
struct ControlPanelView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var wm: WMStore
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
                if !sceneManager.isImmersiveOpen {
                    Divider().overlay(Color.white.opacity(0.14))
                    companionSection
                }
                if sceneManager.isImmersiveOpen && !sceneManager.isMixedTabletopMode {
                    flyNavigationSection
                }
                Divider().overlay(Color.white.opacity(0.14))
                lightingSection
                Divider().overlay(Color.white.opacity(0.14))
                xraySection
                Divider().overlay(Color.white.opacity(0.14))
                renderRadiusSection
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
            ControlPerfBadgeView()
        }
    }

    private var bridgeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("GTNH Bridge")
                    .font(.caption.bold())
                    .foregroundStyle(Color.secondary)
                Spacer()
                Button {
                    bridge.autoReconnectEnabled.toggle()
                } label: {
                    Text(bridge.autoReconnectEnabled ? "Auto-Reconnect: On" : "Auto-Reconnect: Off")
                        .font(.caption2.bold())
                        .foregroundStyle(bridge.autoReconnectEnabled ? Color.black : Color.white)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 30)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(bridge.autoReconnectEnabled ? Color.cyan : Color.gray.opacity(0.32))
                .hoverEffect(.highlight)
            }

            TextField("Host:Port", text: $bridge.hostAddress)
                .textFieldStyle(.roundedBorder)

            Button {
                if bridge.isConnected || bridge.isReconnecting {
                    bridge.disconnect()
                } else {
                    bridge.connect()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: (bridge.isConnected || bridge.isReconnecting) ? "bolt.slash.fill" : "bolt.fill")
                    Text(bridge.isConnected ? "Disconnect" : (bridge.isReconnecting ? bridge.statusText : "Connect"))
                        .font(.subheadline.bold())
                        .lineLimit(1)
                        .fixedSize()
                }
                .foregroundStyle(Color.white)
                .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(bridge.isConnected ? Color.red : (bridge.isReconnecting ? Color.orange : Color.blue))
            .hoverEffect(.highlight)
        }
    }

    private var spaceAndAlertsSection: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    toggleSpace()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: sceneManager.isImmersiveOpen ? "arrow.down.right.and.arrow.up.left" : "visionpro")
                        Text(sceneManager.isImmersiveOpen ? "Exit to Tabletop" : "1:1 Immersive")
                            .font(.subheadline.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity, minHeight: 46)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.isImmersiveOpen ? Color.orange : Color.indigo)
                .disabled(sceneManager.isTransitioningSpace)
                .hoverEffect(.highlight)

                if sceneManager.isImmersiveOpen {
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
                }

                let alertsOpen = !wm.areAllHidden && (wm.primaryWindow(kind: .alerts)?.isVisibleInSpace ?? false)
                Button {
                    if wm.areAllHidden {
                        wm.toggleHideAll()
                        _ = wm.open(.alerts)
                    } else {
                        wm.toggle(.alerts)
                    }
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
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(alertsOpen ? Color.orange.opacity(0.32) : Color.gray.opacity(0.24))
                .hoverEffect(.highlight)
            }
        }
    }

    private var companionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Virtual-Monitor Desk Radar")
                    .font(.caption.bold())
                    .foregroundStyle(Color.secondary)
                Spacer()
                let wailaOpen = !wm.areAllHidden && (wm.primaryWindow(kind: .waila)?.isVisibleInSpace ?? false)
                Button {
                    if wm.areAllHidden {
                        wm.toggleHideAll()
                        _ = wm.open(.waila)
                    } else {
                        wm.toggle(.waila)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "cube.transparent")
                        Text(wailaOpen ? "Hide WAILA" : "Spawn WAILA")
                            .font(.caption.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(wailaOpen ? Color.black : Color.white)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(wailaOpen ? Color.cyan : Color.gray.opacity(0.35))
                .hoverEffect(.highlight)
            }

            HStack(spacing: 8) {
                ForEach(TabletopFootprintPreset.allCases) { preset in
                    Button {
                        sceneManager.applyTabletopFootprint(preset)
                    } label: {
                        Text(preset.rawValue)
                            .font(.caption.bold())
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .fixedSize()
                            .frame(maxWidth: .infinity, minHeight: 38)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .hoverEffect(.highlight)
                }
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                companionToggleButton(
                    title: "Follow Player",
                    icon: "location.fill",
                    active: sceneManager.companionFollowPlayer,
                    tint: .cyan
                ) {
                    sceneManager.companionFollowPlayer.toggle()
                    if sceneManager.companionFollowPlayer {
                        sceneManager.centerDioramaOnPlayer(preserveScaleAndYaw: true)
                    }
                }
                companionToggleButton(
                    title: "Heading-Up",
                    icon: "safari.fill",
                    active: sceneManager.companionHeadingUp,
                    tint: .blue
                ) {
                    sceneManager.companionHeadingUp.toggle()
                }
                companionToggleButton(
                    title: "Auto Y-Slice",
                    icon: "square.stack.3d.down.right",
                    active: sceneManager.companionAutoYSlice,
                    tint: .purple
                ) {
                    sceneManager.companionAutoYSlice.toggle()
                }
                companionToggleButton(
                    title: "20° Desk Tilt",
                    icon: "ipad.landscape",
                    active: sceneManager.companionDeskTiltEnabled,
                    tint: .teal
                ) {
                    sceneManager.companionDeskTiltEnabled.toggle()
                }
                companionToggleButton(
                    title: "Crosshair Box",
                    icon: "plus.viewfinder",
                    active: sceneManager.companionCrosshairHighlight,
                    tint: .orange
                ) {
                    sceneManager.companionCrosshairHighlight.toggle()
                }
                companionToggleButton(
                    title: "Auto WAILA",
                    icon: "scope",
                    active: sceneManager.companionCrosshairWailaSync,
                    tint: .yellow
                ) {
                    sceneManager.companionCrosshairWailaSync.toggle()
                }
                companionToggleButton(
                    title: sceneManager.companionViewLocked ? "View Locked" : "Lock Gestures",
                    icon: sceneManager.companionViewLocked ? "lock.fill" : "lock.open",
                    active: sceneManager.companionViewLocked,
                    tint: .yellow
                ) {
                    sceneManager.companionViewLocked.toggle()
                }
            }
        }
    }

    private func companionToggleButton(
        title: String,
        icon: String,
        active: Bool,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption.bold())
                Text(title)
                    .font(.caption.bold())
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle((active && (tint == .yellow || tint == .cyan)) ? Color.black : Color.white)
            .frame(maxWidth: .infinity, minHeight: 40)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .tint(active ? tint : Color.gray.opacity(0.32))
        .hoverEffect(.highlight)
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
                    sceneManager.liveEnvSync.toggle()
                } label: {
                    Text(sceneManager.liveEnvSync ? "Live Sync: On" : "Live Sync: Off")
                        .font(.caption.bold())
                        .foregroundStyle(sceneManager.liveEnvSync ? Color.black : Color.white)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.liveEnvSync ? Color.green : Color.gray.opacity(0.35))
                .hoverEffect(.highlight)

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
                        .padding(.horizontal, 10)
                        .frame(minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(shadowsOn ? Color.teal : Color.gray.opacity(0.35))
                .hoverEffect(.highlight)
            }

            HStack(spacing: 8) {
                ForEach(TimeOfDay.allCases) { tod in
                    let targetTicks: Float = (tod == .day ? 6000 : (tod == .sunset ? 12600 : 18000))
                    let active = !sceneManager.liveEnvSync && abs(sceneManager.manualTimeTicks - targetTicks) < 900
                    Button {
                        sceneManager.selectTimePreset(tod)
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
            HStack {
                Text("X-Ray Filter")
                    .font(.caption.bold())
                    .foregroundStyle(Color.secondary)
                Spacer()
                if sceneManager.xrayFilter != .off {
                    Button {
                        sceneManager.xrayGhostShell.toggle()
                    } label: {
                        Text(sceneManager.xrayGhostShell ? "Ghost Walls: On" : "Ghost Walls: Off")
                            .font(.caption2.bold())
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(sceneManager.xrayGhostShell ? Color.cyan : Color.gray.opacity(0.35))
                    .hoverEffect(.highlight)
                }
            }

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

    private var renderRadiusSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Render Sphere Radius")
                    .font(.caption.bold())
                    .foregroundStyle(Color.secondary)
                Spacer()
                Text("\(sceneManager.nearChunkRadius * 2 + 1)×\(sceneManager.nearChunkRadius * 2 + 1) chunks")
                    .font(.caption.monospacedDigit().bold())
                    .foregroundStyle(Color.cyan)
            }

            HStack(spacing: 8) {
                ForEach([(2, "5×5 Fast"), (3, "7×7"), (4, "9×9 Wide")], id: \.0) { preset in
                    let active = sceneManager.nearChunkRadius == preset.0
                    Button {
                        sceneManager.nearChunkRadius = preset.0
                        bridge.sendCameraFocus(
                            dim: sceneManager.currentDimension,
                            x: 0, y: 8, z: 0,
                            immersive: sceneManager.isImmersiveOpen,
                            nearRadius: UInt8(clamping: preset.0),
                            dhEnabled: sceneManager.isImmersiveOpen && sceneManager.dhLodEnabled
                        )
                    } label: {
                        Text(preset.1)
                            .font(.subheadline.bold())
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .fixedSize()
                            .frame(maxWidth: .infinity, minHeight: 42)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(active ? Color.cyan : Color.gray.opacity(0.35))
                    .hoverEffect(.highlight)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("HD Render Center")
                        .font(.caption.bold())
                        .foregroundStyle(Color.secondary)
                    Spacer()
                    if sceneManager.isBaseAnchorActiveForCurrentDim, let c = sceneManager.baseAnchorCoord {
                        Text("Base (\(c.x), \(c.y), \(c.z))")
                            .font(.caption2.monospacedDigit().bold())
                            .foregroundStyle(Color.mint)
                    } else {
                        Text("Follows Player")
                            .font(.caption2.bold())
                            .foregroundStyle(Color.secondary)
                    }
                }
                HStack(spacing: 8) {
                    Button {
                        sceneManager.hdAnchorToBase = false
                        bridge.sendCameraFocus(
                            dim: sceneManager.currentDimension,
                            x: 0, y: 8, z: 0,
                            immersive: sceneManager.isImmersiveOpen,
                            nearRadius: UInt8(clamping: sceneManager.nearChunkRadius),
                            dhFlags: sceneManager.activeDhWireFlags(immersive: sceneManager.isImmersiveOpen)
                        )
                    } label: {
                        Text("Player")
                            .font(.caption.bold())
                            .foregroundStyle(!sceneManager.isBaseAnchorActiveForCurrentDim ? Color.black : Color.white)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(!sceneManager.isBaseAnchorActiveForCurrentDim ? Color.cyan : Color.gray.opacity(0.32))
                    .hoverEffect(.highlight)

                    Button {
                        if sceneManager.baseAnchorCoord == nil || sceneManager.baseAnchorDim != sceneManager.currentDimension {
                            sceneManager.setBaseAnchorHere()
                        } else {
                            sceneManager.hdAnchorToBase = true
                        }
                        bridge.sendCameraFocus(
                            dim: sceneManager.currentDimension,
                            x: 0, y: 8, z: 0,
                            immersive: sceneManager.isImmersiveOpen,
                            nearRadius: UInt8(clamping: sceneManager.nearChunkRadius),
                            dhFlags: sceneManager.activeDhWireFlags(immersive: sceneManager.isImmersiveOpen)
                        )
                    } label: {
                        Text("Pin Base")
                            .font(.caption.bold())
                            .foregroundStyle(sceneManager.isBaseAnchorActiveForCurrentDim ? Color.black : Color.white)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(sceneManager.isBaseAnchorActiveForCurrentDim ? Color.mint : Color.gray.opacity(0.32))
                    .hoverEffect(.highlight)

                    Button {
                        sceneManager.setBaseAnchorHere()
                        bridge.sendCameraFocus(
                            dim: sceneManager.currentDimension,
                            x: 0, y: 8, z: 0,
                            immersive: sceneManager.isImmersiveOpen,
                            nearRadius: UInt8(clamping: sceneManager.nearChunkRadius),
                            dhFlags: sceneManager.activeDhWireFlags(immersive: sceneManager.isImmersiveOpen)
                        )
                    } label: {
                        Text("Set Here")
                            .font(.caption.bold())
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(Color.indigo.opacity(0.8))
                    .hoverEffect(.highlight)
                }
            }
            .padding(.top, 2)
            if sceneManager.isImmersiveOpen {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Distant Horizons Range")
                            .font(.caption.bold())
                            .foregroundStyle(Color.white)
                        Spacer()
                        ControlDhStatsLabel()
                    }

                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                        ForEach(DhDistancePreset.allCases) { preset in
                            let active = sceneManager.dhDistancePreset == preset
                            Button {
                                sceneManager.dhDistancePreset = preset
                                bridge.sendCameraFocus(
                                    dim: sceneManager.currentDimension,
                                    x: 0, y: 8, z: 0,
                                    immersive: true,
                                    nearRadius: UInt8(clamping: sceneManager.nearChunkRadius),
                                    dhFlags: sceneManager.activeDhWireFlags(immersive: true)
                                )
                            } label: {
                                Text(preset.shortLabel)
                                    .font(.caption.bold())
                                    .foregroundStyle(active ? (preset == .off ? Color.white : Color.black) : Color.white)
                                    .lineLimit(1)
                                    .fixedSize()
                                    .frame(maxWidth: .infinity, minHeight: 38)
                            }
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.capsule)
                            .tint(active ? (preset == .off ? Color.red.opacity(0.65) : Color.cyan) : Color.gray.opacity(0.32))
                            .hoverEffect(.highlight)
                        }
                    }

                    if sceneManager.dhDistancePreset != .off {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("LOD Detail Quality")
                                .font(.caption2.bold())
                                .foregroundStyle(Color.secondary)
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                                ForEach(DhQualityPreset.allCases) { q in
                                    let active = sceneManager.dhQualityPreset == q
                                    let activeTint: Color = q.isThermalWarningTier ? Color.orange : Color.mint
                                    Button {
                                        sceneManager.dhQualityPreset = q
                                        bridge.sendCameraFocus(
                                            dim: sceneManager.currentDimension,
                                            x: 0, y: 8, z: 0,
                                            immersive: true,
                                            nearRadius: UInt8(clamping: sceneManager.nearChunkRadius),
                                            dhFlags: sceneManager.activeDhWireFlags(immersive: true)
                                        )
                                    } label: {
                                        Text(q.shortLabel)
                                            .font(.caption2.bold())
                                            .foregroundStyle(active ? Color.black : Color.white)
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.85)
                                            .frame(maxWidth: .infinity, minHeight: 36)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .buttonBorderShape(.capsule)
                                    .tint(active ? activeTint : Color.gray.opacity(0.32))
                                    .hoverEffect(.highlight)
                                }
                            }

                            if sceneManager.dhQualityPreset.isThermalWarningTier {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "flame.fill")
                                        .font(.caption)
                                        .foregroundStyle(Color.orange)
                                    Text("Uncapped 8×8 T6 pushes 6M+ tris at 9.2 km and may cause Apple Vision Pro thermal throttling (36–60 fps). Recommended: Max (16×16).")
                                        .font(.caption2)
                                        .foregroundStyle(Color.orange)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(Color.orange.opacity(0.45), lineWidth: 1)
                                )
                            }
                        }

                        HStack(spacing: 8) {
                            Text("DH Horizon Fog")
                                .font(.caption2.bold())
                                .foregroundStyle(Color.secondary)
                            Spacer()
                            Button {
                                sceneManager.dhFogEnabled.toggle()
                            } label: {
                                Text(sceneManager.dhFogEnabled ? "Fog: On" : "Fog: Off")
                                    .font(.caption2.bold())
                                    .foregroundStyle(sceneManager.dhFogEnabled ? Color.black : Color.white)
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 34)
                            }
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.capsule)
                            .tint(sceneManager.dhFogEnabled ? Color.cyan : Color.gray.opacity(0.32))
                            .hoverEffect(.highlight)
                        }
                    }
                }
                .padding(.top, 4)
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
                    let nextY = max(0, sceneManager.maxSubchunkY - 1)
                    if sceneManager.companionAutoYSlice { sceneManager.companionAutoYSlice = false }
                    sceneManager.maxSubchunkY = nextY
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
                    let nextY = min(15, sceneManager.maxSubchunkY + 1)
                    if sceneManager.companionAutoYSlice { sceneManager.companionAutoYSlice = false }
                    sceneManager.maxSubchunkY = nextY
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
                        if sceneManager.companionAutoYSlice { sceneManager.companionAutoYSlice = false }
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

            if !sceneManager.isImmersiveOpen {
                HStack(spacing: 8) {
                    Text("Tabletop Underground")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.secondary)
                    Spacer()
                    Button {
                        sceneManager.tabletopCompactUnderground.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: sceneManager.tabletopCompactUnderground ? "mountain.2.fill" : "arrow.down.to.line.compact")
                            Text(sceneManager.tabletopCompactUnderground ? "Surface Only" : "Full Caves")
                                .font(.caption2.bold())
                        }
                        .foregroundStyle(sceneManager.tabletopCompactUnderground ? Color.black : Color.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(sceneManager.tabletopCompactUnderground ? Color.mint : Color.gray.opacity(0.35))
                    .hoverEffect(.highlight)
                    .help("Hide deep empty bedrock/cave slabs below the player in Tabletop mode")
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
            ControlMeshStatsLabel()
            Spacer()
            Text(String(format: "%.1f TPS · %.0f ms", bridge.tpsDisplay, bridge.msptDisplay))
                .foregroundStyle(bridge.tpsDisplay < 16.0 ? Color.orange : Color.green)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(Color.secondary)
    }

    private func toggleSpace() {
        guard !sceneManager.isTransitioningSpace else { return }
        sceneManager.isTransitioningSpace = true
        Task {
            defer { sceneManager.isTransitioningSpace = false }
            if sceneManager.isImmersiveOpen {
                sceneManager.isIntentionalImmersiveDismiss = true
                if !sceneManager.isTabletopOpen {
                    sceneManager.isTabletopOpen = true
                    openWindow(id: "TabletopVolume")
                }
                await dismissImmersiveSpace()
                sceneManager.isImmersiveOpen = false
                sceneManager.attachToDiorama()
                bridge.sendCameraFocus(
                    dim: sceneManager.currentDimension, x: 0, y: 8, z: 0,
                    immersive: false, nearRadius: UInt8(clamping: sceneManager.nearChunkRadius), dhEnabled: false
                )
            } else {
                let res = await openImmersiveSpace(id: "FullScaleSpace")
                if case .opened = res {
                    sceneManager.isImmersiveOpen = true
                    bridge.sendCameraFocus(
                        dim: sceneManager.currentDimension, x: 0, y: 8, z: 0,
                        immersive: true, nearRadius: UInt8(clamping: sceneManager.nearChunkRadius), dhEnabled: sceneManager.dhLodEnabled
                    )
                    dismissWindow(id: "TabletopVolume")
                    sceneManager.isTabletopOpen = false
                }
            }
        }
    }
}

/// Isolated 1 Hz perf readout so `PerfProfiler` ticks never re-render the full `ControlPanelView` ScrollView!
private struct ControlPerfBadgeView: View {
    @EnvironmentObject private var profiler: PerfProfiler

    var body: some View {
        HStack(spacing: 6) {
            Text(String(format: "%.0f fps · %.0f MB", profiler.fps, profiler.rssMB))
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.secondary)
            if profiler.thermalState != "nominal" {
                Text(profiler.thermalState.uppercased())
                    .font(.caption2.bold())
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (profiler.thermalState == "fair" ? Color.yellow : Color.orange),
                        in: Capsule()
                    )
            }
        }
    }
}

/// Isolated 1 Hz DH tile/triangle label (driven by `PerfProfiler` 1 Hz tick so non-`@Published` counters stay live!).
private struct ControlDhStatsLabel: View {
    @EnvironmentObject private var profiler: PerfProfiler
    @EnvironmentObject private var sceneManager: SceneManager

    var body: some View {
        let _ = profiler.fps
        Text("\(sceneManager.dhDistancePreset.rangeDescription) · \(sceneManager.activeDhTileCount) tiles · \(sceneManager.activeDhTriangles / 1000)k tris")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(sceneManager.dhLodEnabled ? Color.cyan : Color.secondary)
    }
}

/// Isolated 1 Hz near-mesh/triangle label (driven by `PerfProfiler` 1 Hz tick so non-`@Published` counters stay live!).
private struct ControlMeshStatsLabel: View {
    @EnvironmentObject private var profiler: PerfProfiler
    @EnvironmentObject private var sceneManager: SceneManager

    var body: some View {
        let _ = profiler.fps
        Text("\(sceneManager.activeEntitiesCount) meshes · \(sceneManager.activeTriangles / 1000)k tris")
    }
}
