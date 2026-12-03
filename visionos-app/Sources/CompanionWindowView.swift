import SwiftUI

enum CompanionTab: String, CaseIterable, Identifiable {
    case waila = "WAILA"
    case alerts = "Alerts"
    case environment = "Env"
    case dashboards = "GUIs"
    case radar = "Radar"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .waila: return "cube.transparent"
        case .alerts: return "exclamationmark.triangle.fill"
        case .environment: return "cloud.sun.fill"
        case .dashboards: return "rectangle.3.group.fill"
        case .radar: return "dot.radiowaves.left.and.right"
        }
    }
}

/// Detachable native Apple visionOS 2D Liquid Glass Companion Side-Window (`WindowGroup(id: "CompanionWindow")`).
/// Designed to sit cleanly beside your Virtual Monitor's left or right bezel in Shared Space while
/// GTNH Vision's 3D Desk-Radar Tabletop sits below your monitor!
struct CompanionWindowView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var profiler: PerfProfiler
    @EnvironmentObject private var windowManager: SpatialWindowManager
    @EnvironmentObject private var dashboardStore: CustomDashboardStore

    @State private var selectedTab: CompanionTab = .waila
    @State private var alertPulse: Bool = false

    var body: some View {
        let corner = RoundedRectangle(cornerRadius: 28, style: .continuous)
        VStack(spacing: 0) {
            topStatusBar
            Divider().overlay(Color.white.opacity(0.14))
            tabStrip
            Divider().overlay(Color.white.opacity(0.14))
            tabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black.opacity(0.28))
        .clipShape(corner)
        .overlay(corner.strokeBorder(Color.white.opacity(0.20), lineWidth: 1.0))
        .glassBackgroundEffect(in: corner)
        .onAppear {
            sceneManager.isCompanionWindowOpen = true
        }
        .onDisappear {
            sceneManager.isCompanionWindowOpen = false
        }
    }

    private var topStatusBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Circle()
                    .fill(bridge.isConnected ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 1) {
                    Text("GTNH Companion")
                        .font(.subheadline.bold())
                        .foregroundStyle(Color.white)
                    Text("\(bridge.dimensionName) · \(sceneManager.formattedWorldClock) · \(sceneManager.effectiveWeather.rawValue)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if sceneManager.isImmersiveOpen && sceneManager.usePassthrough {
                Button {
                    sceneManager.usePassthrough = false
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.stack.3d.up.fill")
                            .font(.caption2.bold())
                        Text("Topmost")
                            .font(.caption2.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 9)
                    .frame(minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(Color.indigo)
                .hoverEffect(.highlight)
                .help("Switch 1:1 Space to Skybox so visionOS composites Companion strictly on the top-most layer")
            }

            if let topAlert = sceneManager.highestSeverityAlert {
                let isFault = topAlert.severity == "fault"
                let count = sceneManager.alertBeacons.count
                Button {
                    sceneManager.teleportTo(x: topAlert.x, y: topAlert.y, z: topAlert.z)
                    bridge.sendInspectRequest(
                        fx: Float(topAlert.x) + 0.5,
                        fy: Float(topAlert.y) + 0.5,
                        fz: Float(topAlert.z) + 0.5,
                        dim: sceneManager.currentDimension
                    )
                    selectedTab = .waila
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isFault ? "bolt.trianglebadge.exclamationmark.fill" : "exclamationmark.triangle.fill")
                            .font(.caption.bold())
                        Text(count == 1 ? "Focus Fault" : "\(count) Faults")
                            .font(.caption.bold())
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 11)
                    .frame(minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(isFault ? Color.red : Color.orange)
                .overlay(
                    Capsule()
                        .strokeBorder(
                            (isFault ? Color.red : Color.orange).opacity(alertPulse ? 0.95 : 0.20),
                            lineWidth: alertPulse ? 2.4 : 1.0
                        )
                        .scaleEffect(alertPulse ? 1.05 : 1.0)
                )
                .hoverEffect(.highlight)
                .help("Focus 3D Desk Radar on \(topAlert.label) and stream its live WAILA")
                .onAppear {
                    alertPulse = false
                    withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                        alertPulse = true
                    }
                }
                .onDisappear {
                    alertPulse = false
                }
            }

            Button {
                sceneManager.companionCrosshairWailaSync.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: sceneManager.companionCrosshairWailaSync ? "scope" : "hand.tap")
                        .font(.caption.bold())
                    Text(sceneManager.companionCrosshairWailaSync ? "Auto WAILA" : "Manual")
                        .font(.caption.bold())
                        .lineLimit(1)
                        .fixedSize()
                }
                .foregroundStyle(sceneManager.companionCrosshairWailaSync ? Color.black : Color.white)
                .padding(.horizontal, 12)
                .frame(minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(sceneManager.companionCrosshairWailaSync ? Color.yellow : Color.gray.opacity(0.32))
            .hoverEffect(.highlight)
            .help("Automatically inspect whatever block your Minecraft crosshair aims at on your Virtual Monitor")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var tabStrip: some View {
        HStack(spacing: 6) {
            ForEach(CompanionTab.allCases) { tab in
                let active = selectedTab == tab
                let alertBadge = (tab == .alerts) ? sceneManager.alertBeacons.count : 0
                Button {
                    selectedTab = tab
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.systemImage)
                            .font(.caption.bold())
                        Text(tab.rawValue)
                            .font(.caption.bold())
                            .lineLimit(1)
                            .fixedSize()
                        if alertBadge > 0 {
                            Text("\(alertBadge)")
                                .font(.caption2.monospacedDigit().bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.orange, in: Capsule())
                        }
                    }
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(active ? Color.cyan.opacity(0.85) : Color.gray.opacity(0.26))
                .hoverEffect(.highlight)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .waila:
            wailaTabBody
        case .alerts:
            AlertsWindowView()
        case .environment:
            EnvironmentWindowView()
        case .dashboards:
            CustomDashboardCanvasView(store: dashboardStore, lockedDashboardId: nil)
        case .radar:
            ControlPanelView()
        }
    }

    private var wailaTabBody: some View {
        VStack(spacing: 0) {
            if let look = sceneManager.crosshairTargetBlock {
                HStack(spacing: 8) {
                    Image(systemName: "plus.viewfinder")
                        .font(.caption.bold())
                        .foregroundStyle(Color.yellow)
                    Text("Crosshair: (\(look.x), \(look.y), \(look.z))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.88))
                    Spacer()
                    if !sceneManager.companionCrosshairWailaSync {
                        Button {
                            bridge.sendInspectRequest(
                                fx: Float(look.x) + 0.5,
                                fy: Float(look.y) + 0.5,
                                fz: Float(look.z) + 0.5,
                                dim: sceneManager.currentDimension
                            )
                        } label: {
                            Text("Inspect Now")
                                .font(.caption2.bold())
                                .foregroundStyle(Color.black)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 30)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .tint(Color.yellow)
                        .hoverEffect(.highlight)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.yellow.opacity(0.10))
                Divider().overlay(Color.white.opacity(0.10))
            }

            if let result = sceneManager.inspectedBlock {
                InspectorCardView(
                    result: result,
                    isImmersive: sceneManager.isImmersiveOpen,
                    isLockedCopy: false,
                    validationError: nil,
                    onFlyHere: {
                        sceneManager.teleportTo(x: result.x, y: result.y, z: result.z)
                    },
                    onDuplicateAndLock: {
                        windowManager.duplicateAndLockInspector(result: result)
                    },
                    onPinCopyIn3D: {
                        windowManager.pinInspectorCopyIn3D(result: result)
                    },
                    onRetryValidation: nil,
                    onDismiss: {
                        bridge.dismissInspector()
                    }
                )
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "scope")
                        .font(.largeTitle)
                        .foregroundStyle(Color.cyan.opacity(0.85))
                    Text("Hands-Free WAILA Companion")
                        .font(.headline)
                        .foregroundStyle(Color.white)
                    Text("Enable Auto WAILA above to stream the live tooltip of whatever block your Minecraft crosshair aims at on your Virtual Monitor, or tap any block on the 3D Desk Radar.")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.center)
                    if !sceneManager.companionCrosshairWailaSync {
                        Button {
                            sceneManager.companionCrosshairWailaSync = true
                        } label: {
                            Label("Enable Auto Crosshair WAILA", systemImage: "scope")
                                .font(.subheadline.bold())
                                .foregroundStyle(Color.black)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .tint(Color.yellow)
                        .hoverEffect(.highlight)
                    }
                }
                .padding(28)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
