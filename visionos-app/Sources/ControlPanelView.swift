import SwiftUI

/// Core GTNH Controls body hosted inside `SpatialWindowChrome` by `SpatialWindowManager`.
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
            VStack(alignment: .leading, spacing: 12) {
                // Status + Live Perf Summary
                HStack {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(bridge.isConnected ? Color.green : Color.orange)
                            .frame(width: 9, height: 9)
                        Text(bridge.worldName)
                            .font(.subheadline.bold())
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(String(format: "%.0f fps · %.0f MB", profiler.fps, profiler.rssMB))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                }

                // Section 1: Bridge Connection
                VStack(alignment: .leading, spacing: 8) {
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
                        HStack(spacing: 6) {
                            Image(systemName: bridge.isConnected ? "bolt.slash.fill" : "bolt.fill")
                            Text(bridge.isConnected ? "Disconnect" : "Connect")
                                .font(.subheadline.bold())
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(bridge.isConnected ? Color.red : Color.blue)
                    .hoverEffect(.highlight)
                }

                Divider()

                // Section 2: 1:1 ImmersiveSpace & Quick Alerts Window Toggle
                HStack(spacing: 8) {
                    Button {
                        Task {
                            if sceneManager.isImmersiveOpen {
                                // Open Tabletop FIRST before dismissing 1:1 so the transition never cancels
                                if !sceneManager.isTabletopOpen {
                                    sceneManager.isTabletopOpen = true
                                    openWindow(id: "TabletopVolume")
                                }
                                await dismissImmersiveSpace()
                                sceneManager.isImmersiveOpen = false
                                sceneManager.attachToDiorama()
                            } else {
                                // Open 1:1 Space FIRST before dismissing Tabletop so this Task stays alive
                                let res = await openImmersiveSpace(id: "FullScaleSpace")
                                if case .opened = res {
                                    sceneManager.isImmersiveOpen = true
                                    bridge.sendCameraFocus(
                                        dim: 0, x: 0, y: 8, z: 0,
                                        immersive: true, nearRadius: 8, dhEnabled: true
                                    )
                                    dismissWindow(id: "TabletopVolume")
                                    sceneManager.isTabletopOpen = false
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: sceneManager.isImmersiveOpen ? "arrow.down.right.and.arrow.up.left" : "visionpro")
                            Text(sceneManager.isImmersiveOpen ? "Exit 1:1" : "1:1 Space")
                                .font(.subheadline.bold())
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(sceneManager.isImmersiveOpen ? Color.orange : Color.indigo)
                    .hoverEffect(.highlight)

                    Button {
                        windowManager.toggle(.alerts)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: sceneManager.alertBeacons.isEmpty ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                            if !sceneManager.alertBeacons.isEmpty {
                                Text("\(sceneManager.alertBeacons.count)")
                                    .font(.caption.bold())
                            }
                        }
                        .foregroundStyle(sceneManager.alertBeacons.isEmpty ? Color.green : Color.orange)
                        .frame(minWidth: 44, minHeight: 40)
                    }
                    .buttonStyle(.bordered)
                    .hoverEffect(.highlight)
                }

                // 1:1 ImmersiveSpace Fly & Snap Controls
                if sceneManager.isImmersiveOpen {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("1:1 Fly Navigation")
                                .font(.caption.bold())
                                .foregroundStyle(Color.secondary)
                            Spacer()
                            Button {
                                sceneManager.snapImmersiveToPlayer()
                            } label: {
                                Text("Snap Player")
                                    .font(.caption2.bold())
                                    .foregroundStyle(Color.white)
                                    .padding(.horizontal, 8)
                                    .frame(minHeight: 28)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Color.cyan)
                            .hoverEffect(.highlight)
                        }
                        HStack(spacing: 6) {
                            Button("◀ L") { sceneManager.moveImmersive(dx: 3, dy: 0, dz: 0) }
                                .buttonStyle(.bordered).frame(maxWidth: .infinity, minHeight: 32)
                            Button("▲ Fwd") { sceneManager.moveImmersive(dx: 0, dy: 0, dz: 3) }
                                .buttonStyle(.bordered).frame(maxWidth: .infinity, minHeight: 32)
                            Button("▼ Back") { sceneManager.moveImmersive(dx: 0, dy: 0, dz: -3) }
                                .buttonStyle(.bordered).frame(maxWidth: .infinity, minHeight: 32)
                            Button("R ▶") { sceneManager.moveImmersive(dx: -3, dy: 0, dz: 0) }
                                .buttonStyle(.bordered).frame(maxWidth: .infinity, minHeight: 32)
                        }
                        .font(.caption.bold())
                        .foregroundStyle(Color.white)
                        HStack(spacing: 6) {
                            Button("⬆ Up +2m") { sceneManager.moveImmersive(dx: 0, dy: -2, dz: 0) }
                                .buttonStyle(.bordered).frame(maxWidth: .infinity, minHeight: 32)
                            Button("⬇ Down -2m") { sceneManager.moveImmersive(dx: 0, dy: 2, dz: 0) }
                                .buttonStyle(.bordered).frame(maxWidth: .infinity, minHeight: 32)
                        }
                        .font(.caption.bold())
                        .foregroundStyle(Color.white)
                    }
                }

                Divider()

                // Section 3: Lighting & Sky
                VStack(alignment: .leading, spacing: 8) {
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
                            let shadowsOn = sceneManager.isImmersiveOpen
                                ? sceneManager.immersiveShadowsEnabled
                                : sceneManager.tabletopShadowsEnabled
                            Text(shadowsOn ? "Shadows: On" : "Shadows: Off")
                                .font(.caption2.bold())
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 8)
                                .frame(minHeight: 26)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint((sceneManager.isImmersiveOpen ? sceneManager.immersiveShadowsEnabled : sceneManager.tabletopShadowsEnabled) ? Color.teal : Color.gray.opacity(0.35))
                        .hoverEffect(.highlight)
                    }

                    HStack(spacing: 6) {
                        ForEach(TimeOfDay.allCases) { tod in
                            let active = sceneManager.timeOfDay == tod
                            Button {
                                sceneManager.timeOfDay = tod
                            } label: {
                                Text(tod.rawValue)
                                    .font(.caption.bold())
                                    .foregroundStyle(Color.white)
                                    .lineLimit(1)
                                    .fixedSize()
                                    .frame(maxWidth: .infinity, minHeight: 34)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(active ? Color.orange : Color.gray.opacity(0.35))
                            .hoverEffect(.highlight)
                        }
                    }
                }

                Divider()

                // Section 4: X-Ray Infrastructure Filters
                VStack(alignment: .leading, spacing: 8) {
                    Text("X-Ray Filter")
                        .font(.caption.bold())
                        .foregroundStyle(Color.secondary)

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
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
                                    .frame(maxWidth: .infinity, minHeight: 36)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(isSelected ? Color.blue : Color.gray.opacity(0.35))
                            .hoverEffect(.highlight)
                        }
                    }
                }

                Divider()

                // Section 5: Y-Level Slicer & Tabletop Reset
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Y-Slice")
                            .font(.caption.bold())
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Text("Y ≤ \((sceneManager.maxSubchunkY + 1) * 16)")
                            .font(.subheadline.monospacedDigit().bold())
                            .foregroundStyle(Color.white)
                    }

                    HStack(spacing: 8) {
                        Button {
                            sceneManager.maxSubchunkY = max(0, sceneManager.maxSubchunkY - 1)
                        } label: {
                            Text("−16")
                                .font(.subheadline.bold())
                                .foregroundStyle(Color.white)
                                .frame(maxWidth: .infinity, minHeight: 36)
                        }
                        .buttonStyle(.bordered)
                        .hoverEffect(.highlight)

                        Button {
                            sceneManager.maxSubchunkY = min(15, sceneManager.maxSubchunkY + 1)
                        } label: {
                            Text("+16")
                                .font(.subheadline.bold())
                                .foregroundStyle(Color.white)
                                .frame(maxWidth: .infinity, minHeight: 36)
                        }
                        .buttonStyle(.bordered)
                        .hoverEffect(.highlight)
                    }

                    HStack(spacing: 6) {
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
                                    .frame(maxWidth: .infinity, minHeight: 32)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(active ? Color.purple : Color.gray.opacity(0.35))
                            .hoverEffect(.highlight)
                        }
                    }

                    if !sceneManager.isImmersiveOpen {
                        Button {
                            sceneManager.resetDioramaView()
                        } label: {
                            Text("Reset Tabletop View")
                                .font(.subheadline.bold())
                                .foregroundStyle(Color.white)
                                .frame(maxWidth: .infinity, minHeight: 36)
                        }
                        .buttonStyle(.bordered)
                        .hoverEffect(.highlight)
                    }
                }

                // Live Stats Footer
                HStack {
                    Text("\(sceneManager.activeEntitiesCount) meshes · \(sceneManager.activeTriangles / 1000)k tris")
                    Spacer()
                    if let t = bridge.telemetry {
                        Text(String(format: "%.1f TPS", t.tps))
                    }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Color.secondary)
            }
            .padding(14)
        }
    }
}
