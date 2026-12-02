import SwiftUI

struct ControlPanelView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var profiler: PerfProfiler
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header + Live Perf Summary
            HStack {
                HStack(spacing: 8) {
                    Circle()
                        .fill(bridge.isConnected ? Color.green : Color.orange)
                        .frame(width: 10, height: 10)
                    Text(bridge.worldName)
                        .font(.headline)
                }
                Spacer()
                Text(String(format: "%.0f fps · %.0f MB", profiler.fps, profiler.rssMB))
                    .font(.caption.monospacedDigit())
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
                    .frame(maxWidth: .infinity, minHeight: 42)
                }
                .buttonStyle(.borderedProminent)
                .tint(bridge.isConnected ? Color.red : Color.blue)
                .hoverEffect(.highlight)
            }

            Divider()

            // Section 2: 1:1 ImmersiveSpace & Perf HUD
            HStack(spacing: 8) {
                Button {
                    Task {
                        if sceneManager.isImmersiveOpen {
                            await dismissImmersiveSpace()
                            sceneManager.isImmersiveOpen = false
                            sceneManager.attachToDiorama()
                            if !sceneManager.isTabletopOpen {
                                sceneManager.isTabletopOpen = true
                                openWindow(id: "TabletopVolume")
                            }
                        } else {
                            // Close tabletop when entering 1:1 ImmersiveSpace
                            dismissWindow(id: "TabletopVolume")
                            sceneManager.isTabletopOpen = false
                            let res = await openImmersiveSpace(id: "FullScaleSpace")
                            if case .opened = res {
                                sceneManager.isImmersiveOpen = true
                                bridge.sendCameraFocus(
                                    dim: 0, x: 0, y: 8, z: 0,
                                    immersive: true, nearRadius: 8, dhEnabled: true
                                )
                            } else if !sceneManager.isTabletopOpen {
                                sceneManager.isTabletopOpen = true
                                openWindow(id: "TabletopVolume")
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
                    .frame(maxWidth: .infinity, minHeight: 42)
                }
                .buttonStyle(.borderedProminent)
                .tint(sceneManager.isImmersiveOpen ? Color.orange : Color.indigo)
                .hoverEffect(.highlight)

                Button {
                    sceneManager.showPerfHud.toggle()
                } label: {
                    Image(systemName: "chart.bar.xaxis")
                        .foregroundStyle(Color.white)
                        .frame(width: 44, height: 42)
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
                            .buttonStyle(.bordered).frame(maxWidth: .infinity, minHeight: 34)
                        Button("▲ Fwd") { sceneManager.moveImmersive(dx: 0, dy: 0, dz: 3) }
                            .buttonStyle(.bordered).frame(maxWidth: .infinity, minHeight: 34)
                        Button("▼ Back") { sceneManager.moveImmersive(dx: 0, dy: 0, dz: -3) }
                            .buttonStyle(.bordered).frame(maxWidth: .infinity, minHeight: 34)
                        Button("R ▶") { sceneManager.moveImmersive(dx: -3, dy: 0, dz: 0) }
                            .buttonStyle(.bordered).frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .font(.caption.bold())
                    .foregroundStyle(Color.white)
                    HStack(spacing: 6) {
                        Button("⬆ Up +2m") { sceneManager.moveImmersive(dx: 0, dy: -2, dz: 0) }
                            .buttonStyle(.bordered).frame(maxWidth: .infinity, minHeight: 34)
                        Button("⬇ Down -2m") { sceneManager.moveImmersive(dx: 0, dy: 2, dz: 0) }
                            .buttonStyle(.bordered).frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .font(.caption.bold())
                    .foregroundStyle(Color.white)
                }
            }

            Divider()

            // Section 2b: Lighting & Time of Day (Day / Sunset / Night + Tabletop Shadows)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Lighting & Sky")
                        .font(.caption.bold())
                        .foregroundStyle(Color.secondary)
                    Spacer()
                    Button {
                        sceneManager.tabletopShadowsEnabled.toggle()
                    } label: {
                        Text(sceneManager.tabletopShadowsEnabled ? "Shadows: On" : "Shadows: Off")
                            .font(.caption2.bold())
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 8)
                            .frame(minHeight: 28)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(sceneManager.tabletopShadowsEnabled ? Color.teal : Color.gray.opacity(0.35))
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
                                .frame(maxWidth: .infinity, minHeight: 36)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(active ? Color.orange : Color.gray.opacity(0.35))
                        .hoverEffect(.highlight)
                    }
                }
            }

            Divider()

            // Section 3: X-Ray Infrastructure Filters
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
                                .frame(maxWidth: .infinity, minHeight: 38)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(isSelected ? Color.blue : Color.gray.opacity(0.35))
                        .hoverEffect(.highlight)
                    }
                }
            }

            Divider()

            // Section 3b: Maintenance & Fault Beacons
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    HStack(spacing: 6) {
                        Image(systemName: sceneManager.alertBeacons.isEmpty ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(sceneManager.alertBeacons.isEmpty ? Color.green : Color.orange)
                        Text(sceneManager.alertBeacons.isEmpty
                             ? "Machines OK"
                             : "Alerts (\(sceneManager.alertBeacons.count))")
                            .font(.caption.bold())
                            .foregroundStyle(sceneManager.alertBeacons.isEmpty ? Color.secondary : Color.orange)
                    }
                    Spacer()
                    Button {
                        sceneManager.showAlertBeacons.toggle()
                    } label: {
                        Text(sceneManager.showAlertBeacons ? "Beacons: On" : "Beacons: Off")
                            .font(.caption2.bold())
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 8)
                            .frame(minHeight: 26)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(sceneManager.showAlertBeacons ? Color.orange : Color.gray.opacity(0.35))
                    .hoverEffect(.highlight)
                }

                if !sceneManager.alertBeacons.isEmpty {
                    ForEach(sceneManager.alertBeacons.prefix(3)) { alert in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(alert.severity == "fault" ? Color.red : Color.orange)
                                .frame(width: 7, height: 7)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(alert.label)
                                    .font(.caption2.bold())
                                    .foregroundStyle(Color.white)
                                    .lineLimit(1)
                                Text(alert.detail)
                                    .font(.caption2)
                                    .foregroundStyle(Color.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if sceneManager.isImmersiveOpen {
                                Button("Fly") {
                                    sceneManager.flyImmersiveTo(x: alert.x, y: alert.y, z: alert.z)
                                }
                                .font(.caption2.bold())
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }
            }

            Divider()

            // Section 4: Y-Level Slicer & Reset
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
                            .frame(maxWidth: .infinity, minHeight: 38)
                    }
                    .buttonStyle(.bordered)
                    .hoverEffect(.highlight)

                    Button {
                        sceneManager.maxSubchunkY = min(15, sceneManager.maxSubchunkY + 1)
                    } label: {
                        Text("+16")
                            .font(.subheadline.bold())
                            .foregroundStyle(Color.white)
                            .frame(maxWidth: .infinity, minHeight: 38)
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
                                .frame(maxWidth: .infinity, minHeight: 34)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(active ? Color.purple : Color.gray.opacity(0.35))
                        .hoverEffect(.highlight)
                    }
                }

                Button {
                    sceneManager.resetDioramaView()
                    if !sceneManager.isTabletopOpen && !sceneManager.isImmersiveOpen {
                        sceneManager.isTabletopOpen = true
                        openWindow(id: "TabletopVolume")
                    }
                } label: {
                    Text(sceneManager.isTabletopOpen ? "Reset Tabletop View" : "Open Tabletop")
                        .font(.subheadline.bold())
                        .foregroundStyle(sceneManager.isImmersiveOpen ? Color.secondary : Color.white)
                        .frame(maxWidth: .infinity, minHeight: 38)
                }
                .buttonStyle(.bordered)
                .disabled(sceneManager.isImmersiveOpen)
                .hoverEffect(.highlight)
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
        .padding(20)
        .frame(width: 300)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 26))
        .onAppear {
            sceneManager.isControlPanelOpen = true
        }
        .onDisappear {
            sceneManager.isControlPanelOpen = false
        }
    }
}
