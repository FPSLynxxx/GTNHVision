import SwiftUI

/// VR-first GTNH Controls panel designed to Apple visionOS HIG ergonomics:
/// 44–48pt capsule targets, generous spacing, head-relative 1:1 fly controls, and crisp visual hierarchy.
struct ControlPanelView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var windowManager: SpatialWindowManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @State private var newLayoutName: String = ""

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
                savedLayoutsSection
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

    private var companionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Virtual-Monitor Desk Radar")
                    .font(.caption.bold())
                    .foregroundStyle(Color.secondary)
                Spacer()
                Button {
                    openWindow(id: "CompanionWindow")
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sidebar.right")
                        Text("2D Side HUD")
                            .font(.caption.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.isCompanionWindowOpen ? Color.green.opacity(0.75) : Color.cyan)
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
                    let active = !sceneManager.liveEnvSync && sceneManager.timeOfDay == tod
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

    private var savedLayoutsSection: some View {
        let activeModeLabel = windowManager.activeMode == .tabletop ? "Tabletop" : "1:1 Immersive"
        let sortedLayouts = windowManager.savedLayouts.sorted { a, b in
            let aMatches = (a.mode ?? windowManager.activeMode) == windowManager.activeMode
            let bMatches = (b.mode ?? windowManager.activeMode) == windowManager.activeMode
            if aMatches != bMatches { return aMatches }
            return a.createdAt > b.createdAt
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Custom HUD Layouts")
                    .font(.caption.bold())
                    .foregroundStyle(Color.secondary)
                Spacer()
                Text(activeModeLabel)
                    .font(.caption2.bold())
                    .foregroundStyle(windowManager.activeMode == .tabletop ? Color.cyan : Color.indigo)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((windowManager.activeMode == .tabletop ? Color.cyan : Color.indigo).opacity(0.18), in: Capsule())
            }

            HStack(spacing: 8) {
                TextField("Layout name…", text: $newLayoutName)
                    .textFieldStyle(.roundedBorder)
                Button {
                    _ = windowManager.saveCurrentLayout(named: newLayoutName)
                    newLayoutName = ""
                } label: {
                    Text("Save")
                        .font(.caption.bold())
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(Color.cyan)
                .hoverEffect(.highlight)
            }

            if !sortedLayouts.isEmpty {
                VStack(spacing: 6) {
                    ForEach(sortedLayouts) { layout in
                        HStack(spacing: 8) {
                            Button {
                                windowManager.loadSavedLayout(id: layout.id)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "rectangle.3.group")
                                        .font(.caption)
                                    Text(layout.name)
                                        .font(.caption.bold())
                                        .lineLimit(1)
                                    if let m = layout.mode {
                                        Text(m == .tabletop ? "TT" : "1:1")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(m == .tabletop ? Color.cyan : Color.indigo)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 2)
                                            .background((m == .tabletop ? Color.cyan : Color.indigo).opacity(0.22), in: Capsule())
                                    }
                                    Spacer(minLength: 4)
                                    Text("\(Int(round(layout.globalUIScale * 100)))%")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(Color.secondary)
                                }
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 12)
                                .frame(maxWidth: .infinity, minHeight: 40)
                            }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .hoverEffect(.highlight)

                            Button {
                                _ = windowManager.saveCurrentLayout(named: layout.name)
                            } label: {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.caption.bold())
                                    .foregroundStyle(Color.cyan)
                                    .frame(width: 38, height: 38)
                                    .background(Color.cyan.opacity(0.16), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                            .help("Overwrite saved layout with current workspace")

                            Button {
                                windowManager.deleteSavedLayout(id: layout.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption.bold())
                                    .foregroundStyle(Color.red)
                                    .frame(width: 38, height: 38)
                                    .background(Color.red.opacity(0.16), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                            .help("Delete saved layout")
                        }
                    }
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
                            .foregroundStyle(!sceneManager.hdAnchorToBase ? Color.black : Color.white)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(!sceneManager.hdAnchorToBase ? Color.cyan : Color.gray.opacity(0.32))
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
                        Text("\(sceneManager.dhDistancePreset.rangeDescription) · \(sceneManager.activeDhTileCount) tiles · \(sceneManager.activeDhTriangles / 1000)k tris")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(sceneManager.dhLodEnabled ? Color.cyan : Color.secondary)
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
                        HStack(spacing: 8) {
                            Text("LOD Detail Quality")
                                .font(.caption2.bold())
                                .foregroundStyle(Color.secondary)
                            Spacer()
                            ForEach([(false, "16×16 Fast"), (true, "32×32 High")], id: \.0) { q in
                                let active = sceneManager.dhHighQuality == q.0
                                Button {
                                    sceneManager.dhHighQuality = q.0
                                    bridge.sendCameraFocus(
                                        dim: sceneManager.currentDimension,
                                        x: 0, y: 8, z: 0,
                                        immersive: true,
                                        nearRadius: UInt8(clamping: sceneManager.nearChunkRadius),
                                        dhFlags: sceneManager.activeDhWireFlags(immersive: true)
                                    )
                                } label: {
                                    Text(q.1)
                                        .font(.caption2.bold())
                                        .foregroundStyle(active ? Color.black : Color.white)
                                        .padding(.horizontal, 12)
                                        .frame(minHeight: 34)
                                }
                                .buttonStyle(.borderedProminent)
                                .buttonBorderShape(.capsule)
                                .tint(active ? Color.mint : Color.gray.opacity(0.32))
                                .hoverEffect(.highlight)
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

/// Isolated 1 Hz perf readout so `PerfProfiler` ticks never re-render the full 900-line `ControlPanelView` ScrollView!
private struct ControlPerfBadgeView: View {
    @EnvironmentObject private var profiler: PerfProfiler

    var body: some View {
        Text(String(format: "%.0f fps · %.0f MB", profiler.fps, profiler.rssMB))
            .font(.caption.monospacedDigit())
            .foregroundStyle(Color.secondary)
    }
}
