import SwiftUI

/// Routes each spatial window spawned by `WMStore` to its content view wrapped in `WMWindowChromeView`.
/// Uses `WMCachedImageView` for lightweight cached PNG display on locked WAILA cards.
struct WMSpawnedWindowView: View {
    let window: WMWindow
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var wm: WMStore
    @EnvironmentObject private var dashboardStore: CustomDashboardStore

    private var snapEdge: WMDockEdge? {
        guard let snap = wm.activeSnapPreview else { return nil }
        if snap.targetId == window.id { return snap.edge }
        if snap.sourceId == window.id { return snap.edge.opposite }
        return nil
    }

    private var worldPinBlockTarget: (x: Int, y: Int, z: Int)? {
        if let snap = window.payload.lockedSnapshot {
            return (snap.x, snap.y, snap.z)
        }
        if let dashId = window.payload.dashboardId,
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
        WMWindowChromeView(
            window: window,
            lockGroup: wm.lockGroup(for: window.lockGroupId),
            isResizing: wm.resizingWindowId == window.id,
            snapHighlightEdge: snapEdge,
            onFocus: { wm.focus(id: window.id) },
            onRename: { wm.renameWindow(id: window.id, name: $0) },
            onDuplicate: { _ = wm.duplicateWindow(id: window.id) },
            onToggleLive: window.payload.isLockedWaila ? { wm.toggleLiveAutoUpdate(id: window.id) } : nil,
            onTogglePositionLocked: { wm.togglePositionLocked(id: window.id) },
            onMatchNeighborHeight: { wm.matchDockedNeighborHeight(id: window.id) },
            onAdjustDockSlide: { wm.adjustDockedSlide(id: window.id, delta: $0) },
            onUndock: { wm.undock(id: window.id) },
            onCyclePresentation: { wm.cyclePresentation(id: window.id, worldBlock: worldPinBlockTarget) },
            onMinimize: { wm.minimize(id: window.id) },
            onClose: { wm.close(id: window.id) }
        ) {
            statusBarContent
        } content: {
            windowBody
        }
    }

    @ViewBuilder
    private var statusBarContent: some View {
        switch window.kind {
        case .waila:
            let snap = window.payload.lockedSnapshot ?? sceneManager.inspectedBlock
            HStack(spacing: 8) {
                Image(systemName: window.payload.isLockedWaila ? "lock.fill" : "cube.transparent")
                    .foregroundStyle(Color.cyan)
                Text(window.customName ?? snap?.name ?? window.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let snap {
                    Text("(\(snap.x), \(snap.y), \(snap.z))")
                        .font(.callout.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

        case .alerts:
            let count = sceneManager.alertBeacons.count
            HStack(spacing: 8) {
                Image(systemName: count == 0 ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(count == 0 ? Color.green : Color.orange)
                Text(count == 0 ? "All OK" : "\(count) Alerts")
                    .font(.subheadline.bold())
                    .foregroundStyle(count == 0 ? Color.green : Color.orange)
                Spacer(minLength: 0)
            }

        case .environment:
            HStack(spacing: 8) {
                Image(systemName: sceneManager.effectiveWeather.systemImage)
                    .foregroundStyle(Color.yellow)
                Text("\(sceneManager.formattedWorldClock) · Day \(sceneManager.dayCount)")
                    .font(.body.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
            }

        case .dashboards, .custom:
            HStack(spacing: 8) {
                Image(systemName: window.kind.systemImage)
                    .foregroundStyle(Color.cyan)
                Text(window.displayTitle)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private var windowBody: some View {
        switch window.kind {
        case .waila:
            if let snap = window.payload.lockedSnapshot ?? sceneManager.inspectedBlock {
                VStack(spacing: 10) {
                    if let key = window.payload.cachedImageKey {
                        WMCachedImageView(cacheKey: key, fallbackBase64: snap.wailaImage, cache: wm.imageCache)
                            .frame(maxHeight: 150)
                            .padding(.horizontal, 12)
                            .padding(.top, 10)
                    }
                    InspectorCardView(
                        result: snap,
                        isImmersive: sceneManager.isImmersiveOpen,
                        isLockedCopy: window.payload.isLockedWaila,
                        validationError: window.payload.validationError,
                        onFlyHere: { sceneManager.teleportTo(x: snap.x, y: snap.y, z: snap.z) },
                        onDuplicateAndLock: { _ = wm.duplicateAndLockWaila(result: snap) },
                        onPinCopyIn3D: {
                            _ = wm.duplicateAndLockWaila(
                                result: snap,
                                presentation: .worldPinned(x: snap.x, y: snap.y, z: snap.z)
                            )
                        },
                        onRetryValidation: { wm.validateLockedWindows(using: bridge) },
                        onDismiss: { wm.close(id: window.id) }
                    )
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "cube.transparent")
                        .font(.title2)
                        .foregroundStyle(Color.cyan)
                    Text("Pinch any block to inspect its live WAILA readout")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

        case .alerts:
            AlertsWindowView()

        case .dashboards:
            CustomDashboardCanvasView(
                store: dashboardStore,
                lockedDashboardId: window.payload.dashboardId
            )

        case .environment:
            EnvironmentWindowView()

        case .custom:
            VStack(spacing: 10) {
                Image(systemName: "macwindow")
                    .font(.largeTitle)
                    .foregroundStyle(Color.cyan)
                Text(window.displayTitle)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Full Machine Alerts window body rendered inside spawned `.alerts` spatial windows.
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
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
            }

            Divider()

            if sceneManager.alertBeacons.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title)
                        .foregroundStyle(Color.green.opacity(0.85))
                    Text("No GregTech power fails, maintenance, or structure faults detected.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(sceneManager.alertBeacons) { alert in
                            HStack(spacing: 10) {
                                Image(systemName: alert.kind == "powerfail" ? "bolt.trianglebadge.exclamationmark.fill" : "exclamationmark.circle.fill")
                                    .font(.callout)
                                    .foregroundStyle(alert.severity == "fault" ? Color.red : Color.orange)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(alert.label)
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text("\(alert.detail) · \(alert.x), \(alert.y), \(alert.z)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 6)
                                Button("Focus") {
                                    if sceneManager.isImmersiveOpen {
                                        sceneManager.flyImmersiveTo(x: alert.x, y: alert.y, z: alert.z)
                                    } else {
                                        sceneManager.focusTabletopOn(x: alert.x, y: alert.y, z: alert.z)
                                    }
                                }
                                .font(.subheadline.bold())
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                                .frame(minWidth: 64, minHeight: 44)
                                .contentShape(.hoverEffect, Capsule())
                                .hoverEffect(.highlight)
                            }
                            .padding(12)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
