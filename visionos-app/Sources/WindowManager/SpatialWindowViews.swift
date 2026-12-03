import SwiftUI

/// Routes each `SpatialWindow` (including tabbed stacks, compact `.statusBar` HUD strips,
/// and multi-instance 3D pinned machine cards) to its SwiftUI content wrapped in `SpatialWindowChrome`.
struct SpatialManagedWindowView: View {
    let window: SpatialWindow
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var profiler: PerfProfiler
    @EnvironmentObject private var windowManager: SpatialWindowManager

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
            onCyclePin: { windowManager.cyclePinMode(id: window.id, worldBlock: worldPinBlockTarget) }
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
            InspectorCompactHudStrip(snapshot: target.pinnedInspectSnapshot)
        case .alerts:
            AlertsCompactHudStrip()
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
                    isPinnedCopy: target.isPinnedCopy,
                    onFlyHere: {
                        sceneManager.flyImmersiveTo(x: result.x, y: result.y, z: result.z)
                    },
                    onPinCopyIn3D: {
                        windowManager.pinInspectorCopyIn3D(result: result)
                    },
                    onDismiss: {
                        windowManager.close(id: target.id)
                    }
                )
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Tap any block to inspect its 1:1 WAILA tooltip")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(20)
            }
        case .alerts:
            AlertsWindowView()
        }
    }
}

// MARK: - True Compact 1-Row Status Bar HUD Strips

private struct ControlsCompactHudStrip: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    var body: some View {
        HStack(spacing: 8) {
            Button {
                toggleSpace()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: sceneManager.isImmersiveOpen ? "arrow.down.right.and.arrow.up.left" : "visionpro")
                    Text(sceneManager.isImmersiveOpen ? "Exit 1:1" : "1:1")
                        .font(.caption.bold())
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 8)
                .frame(minHeight: 28)
            }
            .buttonStyle(.borderedProminent)
            .tint(sceneManager.isImmersiveOpen ? Color.orange : Color.indigo)
            .hoverEffect(.highlight)

            Button {
                cycleXRay()
            } label: {
                Text("X-Ray: \(sceneManager.xrayFilter.rawValue)")
                    .font(.caption2.bold())
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 28)
            }
            .buttonStyle(.borderedProminent)
            .tint(sceneManager.xrayFilter == .off ? Color.gray.opacity(0.35) : Color.blue)
            .hoverEffect(.highlight)

            HStack(spacing: 3) {
                Button("-") {
                    sceneManager.maxSubchunkY = max(0, sceneManager.maxSubchunkY - 1)
                }
                .buttonStyle(.bordered)
                .frame(width: 26, height: 26)
                Text("Y≤\((sceneManager.maxSubchunkY + 1) * 16)")
                    .font(.caption2.monospacedDigit().bold())
                    .foregroundStyle(Color.white)
                    .frame(minWidth: 42)
                Button("+") {
                    sceneManager.maxSubchunkY = min(15, sceneManager.maxSubchunkY + 1)
                }
                .buttonStyle(.bordered)
                .frame(width: 26, height: 26)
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
                    bridge.sendCameraFocus(dim: 0, x: 0, y: 8, z: 0, immersive: true, nearRadius: 8, dhEnabled: true)
                    dismissWindow(id: "TabletopVolume")
                    sceneManager.isTabletopOpen = false
                }
            }
        }
    }
}

private struct InspectorCompactHudStrip: View {
    let snapshot: InspectResult?
    @EnvironmentObject private var sceneManager: SceneManager

    var body: some View {
        let res = snapshot ?? sceneManager.inspectedBlock
        HStack(spacing: 8) {
            Image(systemName: "cube.transparent")
                .font(.caption.bold())
                .foregroundStyle(Color.cyan)
            if let res {
                Text(res.name)
                    .font(.caption.bold())
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                Text("(\(res.x), \(res.y), \(res.z))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if sceneManager.isImmersiveOpen {
                    Button("Fly") {
                        sceneManager.flyImmersiveTo(x: res.x, y: res.y, z: res.z)
                    }
                    .font(.caption2.bold())
                    .buttonStyle(.borderedProminent)
                    .tint(Color.cyan)
                    .hoverEffect(.highlight)
                }
            } else {
                Text("Tap any block to inspect")
                    .font(.caption)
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
        HStack(spacing: 8) {
            Image(systemName: count == 0 ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(count == 0 ? Color.green : Color.orange)
            Text(count == 0 ? "All Machines OK" : "\(count) Fault\(count == 1 ? "" : "s")")
                .font(.caption.bold())
                .foregroundStyle(count == 0 ? Color.green : Color.orange)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button(sceneManager.showAlertBeacons ? "Beacons" : "Muted") {
                sceneManager.showAlertBeacons.toggle()
            }
            .font(.caption2.bold())
            .buttonStyle(.borderedProminent)
            .tint(sceneManager.showAlertBeacons ? Color.orange : Color.gray.opacity(0.35))
            .hoverEffect(.highlight)
        }
    }
}

// MARK: - Full Alerts Window Body

struct AlertsWindowView: View {
    @EnvironmentObject private var sceneManager: SceneManager

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: sceneManager.alertBeacons.isEmpty ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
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
                        .font(.caption2.bold())
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 28)
                }
                .buttonStyle(.borderedProminent)
                .tint(sceneManager.showAlertBeacons ? Color.orange : Color.gray.opacity(0.35))
                .hoverEffect(.highlight)
            }

            Divider()
                .overlay(Color.white.opacity(0.14))

            if sceneManager.alertBeacons.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(Color.green.opacity(0.85))
                    Text("No GregTech maintenance or structure faults detected.")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(sceneManager.alertBeacons) { alert in
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(alert.severity == "fault" ? Color.red : Color.orange)
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(alert.label)
                                        .font(.caption.bold())
                                        .foregroundStyle(Color.white)
                                        .lineLimit(1)
                                    Text("\(alert.detail) · \(alert.x), \(alert.y), \(alert.z)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(Color.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                if sceneManager.isImmersiveOpen {
                                    Button("Fly") {
                                        sceneManager.flyImmersiveTo(x: alert.x, y: alert.y, z: alert.z)
                                    }
                                    .font(.caption2.bold())
                                    .buttonStyle(.bordered)
                                    .hoverEffect(.highlight)
                                }
                            }
                            .padding(8)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
