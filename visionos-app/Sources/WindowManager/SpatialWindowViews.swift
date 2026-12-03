import SwiftUI

/// Routes each `SpatialWindow` (including tabbed stacks, compact `.statusBar` HUD strips,
/// and independent duplicated & locked WAILA cards) to its SwiftUI content wrapped in `SpatialWindowChrome`.
struct SpatialManagedWindowView: View {
    let window: SpatialWindow
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var profiler: PerfProfiler
    @EnvironmentObject private var windowManager: SpatialWindowManager
    @EnvironmentObject private var dashboardStore: CustomDashboardStore

    private var members: [SpatialWindow] {
        windowManager.tabMembers(for: window.id)
    }

    private var activeTab: SpatialWindow {
        windowManager.activeTabWindow(for: window.id) ?? window
    }

    private var snapEdgeForThisWindow: DockEdge? {
        guard let snap = windowManager.activeSnapPreview else { return nil }
        guard case .edge(let edge) = snap.kind else { return nil }
        if snap.targetId == window.id { return edge }
        if snap.sourceId == window.id { return edge.opposite }
        return nil
    }

    private var isTabMergeTarget: Bool {
        guard let snap = windowManager.activeSnapPreview else { return false }
        return snap.kind == .tabMerge && snap.targetId == window.id
    }

    private var worldPinBlockTarget: (x: Int, y: Int, z: Int)? {
        if let snap = activeTab.pinnedInspectSnapshot {
            return (snap.x, snap.y, snap.z)
        }
        // If this is a popped-out Custom GUI, auto-target its first manually assigned world block for 3D pinning!
        if let dashId = activeTab.poppedDashboardId,
           let dash = dashboardStore.dashboards.first(where: { $0.id == dashId }) {
            for widget in dash.widgets {
                if case .worldBlock(let x, let y, let z, _, _) = widget.source {
                    return (x, y, z)
                }
            }
        }
        if let r = sceneManager.inspectedBlock {
            return (r.x, r.y, r.z)
        }
        if let firstAlert = sceneManager.alertBeacons.first {
            return (firstAlert.x, firstAlert.y, firstAlert.z)
        }
        return nil
    }

    var body: some View {
        SpatialWindowChrome(
            window: window,
            tabMembers: members,
            activeTabId: activeTab.id,
            isResizing: windowManager.resizingWindowId == window.id,
            snapHighlightEdge: snapEdgeForThisWindow,
            isTabMergeTarget: isTabMergeTarget,
            onSelectTab: { tabId in windowManager.selectTab(hostId: window.id, tabId: tabId) },
            onDetachTab: { tabId in windowManager.detachTab(tabId: tabId) },
            onMinimize: { windowManager.minimize(id: window.id) },
            onClose: { windowManager.close(id: window.id) },
            onUndock: { windowManager.undock(id: window.id) },
            onCyclePin: { windowManager.cyclePinMode(id: window.id, worldBlock: worldPinBlockTarget) },
            onRename: { newTitle in windowManager.renameWindow(id: window.id, customTitle: newTitle) },
            onToggleLiveRefresh: { windowManager.toggleLiveRefresh(id: window.id) },
            onFocus: { windowManager.focus(id: window.id) }
        ) {
            compactStrip(for: activeTab)
        } content: {
            fullBody(for: activeTab)
        }
    }

    @ViewBuilder
    private func compactStrip(for target: SpatialWindow) -> some View {
        switch target.kind {
        case .controls:
            ControlsCompactHudStrip()
        case .inspector:
            InspectorCompactHudStrip(
                snapshot: target.pinnedInspectSnapshot,
                customTitle: target.customTitle,
                validationError: target.validationError
            )
        case .alerts:
            AlertsCompactHudStrip()
        case .dashboards:
            let resolvedDash: CustomDashboardSpec? = {
                if let pid = target.poppedDashboardId {
                    return dashboardStore.dashboards.first { $0.id == pid }
                }
                return dashboardStore.activeDashboard
            }()
            HStack(spacing: 10) {
                Image(systemName: resolvedDash?.icon ?? "rectangle.3.group.fill")
                    .foregroundStyle(Color.cyan)
                Text(target.customTitle?.isEmpty == false ? target.customTitle! : (resolvedDash?.title ?? target.title))
                    .font(.subheadline.bold())
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text("\(resolvedDash?.widgets.count ?? 0) widgets")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.secondary)
            }
        case .environment:
            HStack(spacing: 8) {
                Image(systemName: sceneManager.effectiveWeather.systemImage)
                    .foregroundStyle(sceneManager.isRainHazardActive ? Color.orange : Color.yellow)
                Text("\(sceneManager.formattedWorldClock) · Day \(sceneManager.dayCount)")
                    .font(.subheadline.monospacedDigit().bold())
                    .foregroundStyle(Color.white)
                Text("· \(sceneManager.effectiveWeather.rawValue) · \(sceneManager.biomeName)")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private func fullBody(for target: SpatialWindow) -> some View {
        switch target.kind {
        case .controls:
            ControlPanelView()
        case .inspector:
            if let result = target.pinnedInspectSnapshot ?? sceneManager.inspectedBlock {
                InspectorCardView(
                    result: result,
                    isImmersive: sceneManager.isImmersiveOpen,
                    isLockedCopy: target.isLockedCopy,
                    validationError: target.validationError,
                    onFlyHere: {
                        sceneManager.teleportTo(x: result.x, y: result.y, z: result.z)
                    },
                    onDuplicateAndLock: {
                        windowManager.duplicateAndLockInspector(result: result)
                    },
                    onPinCopyIn3D: {
                        windowManager.pinInspectorCopyIn3D(result: result)
                    },
                    onRetryValidation: {
                        windowManager.validateLockedElement(id: target.id, using: bridge)
                    },
                    onDismiss: {
                        windowManager.close(id: target.id)
                    }
                )
            } else {
                VStack(spacing: 14) {
                    ProgressView()
                    Text("Look at any block and pinch to inspect its 1:1 WAILA tooltip")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.30), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1.0)
                )
                .padding(16)
            }
        case .alerts:
            AlertsWindowView()
        case .dashboards:
            CustomDashboardCanvasView(
                store: dashboardStore,
                lockedDashboardId: target.poppedDashboardId
            )
        case .environment:
            EnvironmentWindowView()
        }
    }
}

// MARK: - Apple HIG Compact 1-Row Status Bar HUD Strips (44pt Capsule Targets)

private struct ControlsCompactHudStrip: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    var body: some View {
        HStack(spacing: 10) {
            Button {
                toggleSpace()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: sceneManager.isImmersiveOpen ? "arrow.down.right.and.arrow.up.left" : "visionpro")
                    Text(sceneManager.isImmersiveOpen ? "Tabletop" : "1:1")
                        .font(.subheadline.bold())
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 12)
                .frame(minHeight: 40)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(sceneManager.isImmersiveOpen ? Color.orange : Color.indigo)
            .hoverEffect(.highlight)

            Button {
                cycleXRay()
            } label: {
                Text("X-Ray: \(sceneManager.xrayFilter.rawValue)")
                    .font(.caption.bold())
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 40)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(sceneManager.xrayFilter == .off ? Color.gray.opacity(0.35) : Color.blue)
            .hoverEffect(.highlight)

            HStack(spacing: 6) {
                Button("−") {
                    sceneManager.maxSubchunkY = max(0, sceneManager.maxSubchunkY - 1)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .frame(width: 40, height: 40)
                Text("Y≤\((sceneManager.maxSubchunkY + 1) * 16)")
                    .font(.caption.monospacedDigit().bold())
                    .foregroundStyle(Color.white)
                    .frame(minWidth: 48)
                Button("+") {
                    sceneManager.maxSubchunkY = min(15, sceneManager.maxSubchunkY + 1)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .frame(width: 40, height: 40)
            }

            Spacer(minLength: 0)
        }
    }

    private func cycleXRay() {
        let all = XRayFilter.allCases
        if let idx = all.firstIndex(of: sceneManager.xrayFilter) {
            sceneManager.xrayFilter = all[(idx + 1) % all.count]
        }
    }

    private func toggleSpace() {
        Task {
            if sceneManager.isImmersiveOpen {
                if !sceneManager.isTabletopOpen {
                    sceneManager.isTabletopOpen = true
                    openWindow(id: "TabletopVolume")
                }
                await dismissImmersiveSpace()
                sceneManager.isImmersiveOpen = false
                sceneManager.attachToDiorama()
            } else {
                let res = await openImmersiveSpace(id: "FullScaleSpace")
                if case .opened = res {
                    sceneManager.isImmersiveOpen = true
                    bridge.sendCameraFocus(
                        dim: sceneManager.currentDimension,
                        x: 0, y: 8, z: 0,
                        immersive: true,
                        nearRadius: UInt8(clamping: sceneManager.nearChunkRadius),
                        dhEnabled: true
                    )
                    dismissWindow(id: "TabletopVolume")
                    sceneManager.isTabletopOpen = false
                }
            }
        }
    }
}

private struct InspectorCompactHudStrip: View {
    let snapshot: InspectResult?
    var customTitle: String? = nil
    var validationError: String? = nil
    @EnvironmentObject private var sceneManager: SceneManager

    var body: some View {
        let res = snapshot ?? sceneManager.inspectedBlock
        HStack(spacing: 10) {
            Image(systemName: validationError != nil ? "exclamationmark.triangle.fill" : (snapshot != nil ? "lock.fill" : "cube.transparent"))
                .font(.callout.bold())
                .foregroundStyle(validationError != nil ? Color.red : Color.cyan)
            if let res {
                Text(customTitle?.isEmpty == false ? customTitle! : res.name)
                    .font(.subheadline.bold())
                    .foregroundStyle(validationError != nil ? Color.orange : Color.white)
                    .lineLimit(1)
                Text(validationError != nil ? "Invalid" : "(\(res.x), \(res.y), \(res.z))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(validationError != nil ? Color.red : Color.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if snapshot != nil || sceneManager.isImmersiveOpen {
                    Button {
                        sceneManager.teleportTo(x: res.x, y: res.y, z: res.z)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "location.fill")
                            Text("Teleport")
                        }
                        .font(.subheadline.bold())
                        .padding(.horizontal, 10)
                        .frame(minHeight: 40)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(Color.cyan)
                    .hoverEffect(.highlight)
                }
            } else {
                Text("Pinch any block to inspect")
                    .font(.subheadline)
                    .foregroundStyle(Color.secondary)
                Spacer(minLength: 0)
            }
        }
    }
}

private struct AlertsCompactHudStrip: View {
    @EnvironmentObject private var sceneManager: SceneManager

    var body: some View {
        let count = sceneManager.alertBeacons.count
        HStack(spacing: 10) {
            Image(systemName: count == 0 ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(count == 0 ? Color.green : Color.orange)
            Text(count == 0 ? "All OK" : "\(count) Alert\(count == 1 ? "" : "s")")
                .font(.subheadline.bold())
                .foregroundStyle(count == 0 ? Color.green : Color.orange)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button(sceneManager.showAlertBeacons ? "Beacons" : "Muted") {
                sceneManager.showAlertBeacons.toggle()
            }
            .font(.caption.bold())
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(sceneManager.showAlertBeacons ? Color.orange : Color.gray.opacity(0.35))
            .frame(minHeight: 40)
            .hoverEffect(.highlight)
        }
    }
}

// MARK: - Full Machine Alerts Window Body (Apple HIG 44pt Targets)

struct AlertsWindowView: View {
    @EnvironmentObject private var sceneManager: SceneManager

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: sceneManager.alertBeacons.isEmpty ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(sceneManager.alertBeacons.isEmpty ? Color.green : Color.orange)
                    Text(sceneManager.alertBeacons.isEmpty
                         ? "All Machines OK"
                         : "\(sceneManager.alertBeacons.count) Active Alert\(sceneManager.alertBeacons.count == 1 ? "" : "s")")
                        .font(.subheadline.bold())
                        .foregroundStyle(sceneManager.alertBeacons.isEmpty ? Color.green : Color.orange)
                }
                Spacer()
                Button {
                    sceneManager.showAlertBeacons.toggle()
                } label: {
                    Text(sceneManager.showAlertBeacons ? "Beacons: On" : "Beacons: Off")
                        .font(.caption.bold())
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(sceneManager.showAlertBeacons ? Color.orange : Color.gray.opacity(0.35))
                .hoverEffect(.highlight)
            }

            Divider()
                .overlay(Color.white.opacity(0.16))

            if sceneManager.alertBeacons.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title)
                        .foregroundStyle(Color.green.opacity(0.85))
                    Text("No GregTech power fails, maintenance, or structure faults detected.")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(sceneManager.alertBeacons) { alert in
                            HStack(spacing: 10) {
                                Image(systemName: alert.kind == "powerfail" ? "bolt.trianglebadge.exclamationmark.fill" : "exclamationmark.circle.fill")
                                    .font(.callout)
                                    .foregroundStyle(alert.severity == "fault" ? Color.red : Color.orange)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(alert.label)
                                        .font(.subheadline.bold())
                                        .foregroundStyle(Color.white)
                                        .lineLimit(1)
                                    Text("\(alert.detail) · \(alert.x), \(alert.y), \(alert.z)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(Color.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 6)
                                if sceneManager.isImmersiveOpen {
                                    Button("Fly") {
                                        sceneManager.flyImmersiveTo(x: alert.x, y: alert.y, z: alert.z)
                                    }
                                    .font(.subheadline.bold())
                                    .buttonStyle(.bordered)
                                    .buttonBorderShape(.capsule)
                                    .frame(minWidth: 56, minHeight: 40)
                                    .hoverEffect(.highlight)
                                }
                            }
                            .padding(10)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
