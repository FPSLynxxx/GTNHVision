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

    private var worldPinTargetInfo: (x: Int, y: Int, z: Int, label: String)? {
        if let snap = window.payload.lockedSnapshot {
            return (snap.x, snap.y, snap.z, "\(snap.name) · \(snap.x), \(snap.y), \(snap.z)")
        }
        if let dashId = window.payload.dashboardId,
           let dash = dashboardStore.dashboards.first(where: { $0.id == dashId }) {
            for widget in dash.widgets {
                if let firstCoord = widget.source.boundBlockCoords {
                    return (firstCoord.x, firstCoord.y, firstCoord.z, "\(widget.label) · \(firstCoord.x), \(firstCoord.y), \(firstCoord.z)")
                }
            }
        }
        if let r = sceneManager.inspectedBlock {
            return (r.x, r.y, r.z, "\(r.name) · \(r.x), \(r.y), \(r.z)")
        }
        if let firstAlert = sceneManager.alertBeacons.first {
            return (firstAlert.x, firstAlert.y, firstAlert.z, "\(firstAlert.label) · \(firstAlert.x), \(firstAlert.y), \(firstAlert.z)")
        }
        return nil
    }

    private var worldPinBlockTarget: (x: Int, y: Int, z: Int)? {
        worldPinTargetInfo.map { ($0.x, $0.y, $0.z) }
    }

    var body: some View {
        if window.kind == .tabletop && window.presentation != .statusBar {
            WMTabletopStageBarView(
                window: window,
                lockGroup: wm.lockGroup(for: window.lockGroupId),
                isDockMaster: wm.isDockMaster(id: window.id),
                dockedChildCount: wm.dockedDescendantCount(for: window.id),
                dockMasterTitle: window.dock != nil ? wm.dockMasterWindow(for: window.id)?.displayTitle : nil,
                isResizing: wm.resizingWindowId == window.id,
                onFocus: { wm.focus(id: window.id) },
                onRename: { wm.renameWindow(id: window.id, name: $0) },
                onTogglePositionLocked: { wm.togglePositionLocked(id: window.id) },
                onMatchNeighborHeight: { wm.matchDockedNeighborHeight(id: window.id) },
                onAdjustDockSlide: { wm.adjustDockedSlide(id: window.id, delta: $0) },
                onUndock: { wm.undock(id: window.id) },
                onCollapseToStatusBar: { wm.setPresentation(id: window.id, mode: .statusBar) },
                onMinimize: { wm.minimize(id: window.id) }
            )
        } else {
            WMWindowChromeView(
                window: window,
                lockGroup: wm.lockGroup(for: window.lockGroupId),
                isDockMaster: wm.isDockMaster(id: window.id),
                dockedChildCount: wm.dockedDescendantCount(for: window.id),
                dockMasterTitle: window.dock != nil ? wm.dockMasterWindow(for: window.id)?.displayTitle : nil,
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
                onCollapseToStatusBar: { wm.setPresentation(id: window.id, mode: .statusBar) },
                onPinIn3DWorld: worldPinBlockTarget.map { target in
                    { wm.setPresentation(id: window.id, mode: .worldPinned(x: target.x, y: target.y, z: target.z)) }
                },
                worldPinTargetLabel: worldPinTargetInfo?.label,
                onRestoreFromStatusBar: { wm.setPresentation(id: window.id, mode: .floating) },
                onMinimize: { wm.minimize(id: window.id) },
                onClose: { wm.close(id: window.id) }
            ) {
                statusBarContent
            } content: {
                windowBody
            }
        }
    }

    @ViewBuilder
    private var statusBarContent: some View {
        switch window.kind {
        case .tabletop:
            HStack(spacing: 8) {
                Image(systemName: "cube.fill")
                    .foregroundStyle(Color.cyan)
                Text(window.displayTitle)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(sceneManager.dimensionName)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }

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
        case .tabletop:
            Color.clear

        case .waila:
            if let snap = window.payload.lockedSnapshot ?? sceneManager.inspectedBlock {
                WMLockedAwareWailaBodyView(
                    window: window,
                    snap: snap,
                    cache: wm.imageCache,
                    isImmersive: sceneManager.isImmersiveOpen,
                    onFlyHere: { sceneManager.teleportTo(x: snap.x, y: snap.y, z: snap.z) },
                    onDuplicateAndLock: { _ = wm.duplicateAndLockWaila(result: snap, dim: sceneManager.currentDimension) },
                    onPinCopyIn3D: { _ = wm.pinWailaInWorld(result: snap, dim: sceneManager.currentDimension) },
                    onRetryValidation: {
                        if window.payload.isLockedWaila {
                            wm.validateLockedWindows(using: bridge, currentDim: sceneManager.currentDimension)
                        } else if bridge.isConnected {
                            bridge.sendInspectRequest(
                                fx: Float(snap.x) + 0.5,
                                fy: Float(snap.y) + 0.5,
                                fz: Float(snap.z) + 0.5,
                                dim: sceneManager.currentDimension
                            )
                        }
                    },
                    onDismiss: { wm.close(id: window.id) }
                )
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

/// Option A — Floating Holographic Stage Bottom Bar for `.tabletop` inside `SpatialWM`:
/// Leaves the entire 3D miniature world above 100% unobstructed (zero glass pane or top bar blocking terrain!)
/// while exposing full SpatialWM docking, Master indicator, resize feedback, Recenter, 1:1 Space & Quick Menu.
struct WMTabletopStageBarView: View {
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var wm: WMStore

    let window: WMWindow
    var lockGroup: WMLockGroup? = nil
    var isDockMaster: Bool = false
    var dockedChildCount: Int = 0
    var dockMasterTitle: String? = nil
    let isResizing: Bool
    let onFocus: () -> Void
    let onRename: (String) -> Void
    let onTogglePositionLocked: () -> Void
    let onMatchNeighborHeight: () -> Void
    let onAdjustDockSlide: (Float) -> Void
    let onUndock: () -> Void
    let onCollapseToStatusBar: () -> Void
    let onMinimize: () -> Void

    @State private var isEditingName: Bool = false
    @State private var draftName: String = ""
    @FocusState private var nameFieldFocused: Bool

    var body: some View {
        let shape = Capsule()
        let outlineColor: Color? = lockGroup?.color.swiftUIColor.opacity(0.75)
            ?? (isDockMaster
                ? Color.yellow.opacity(0.76)
                : (window.dock != nil ? Color.accentColor.opacity(0.55) : nil))

        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "cube.fill")
                    .font(.callout.weight(.bold))
                    .foregroundStyle(Color.cyan)
                    .accessibilityHidden(true)

                if isEditingName {
                    TextField("Tabletop Name", text: $draftName)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.weight(.medium))
                        .frame(minWidth: 110, maxWidth: 170)
                        .focused($nameFieldFocused)
                        .onAppear {
                            Task { @MainActor in nameFieldFocused = true }
                        }
                        .onSubmit {
                            onRename(draftName)
                            isEditingName = false
                        }
                    WMHigIconButton(
                        systemImage: "checkmark",
                        label: "Save Name",
                        tint: Color.accentColor.opacity(0.22),
                        foreground: Color.accentColor
                    ) {
                        onRename(draftName)
                        isEditingName = false
                    }
                    WMHigIconButton(
                        systemImage: "xmark",
                        label: "Cancel Rename",
                        tint: Color.secondary.opacity(0.16)
                    ) {
                        isEditingName = false
                    }
                } else {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(window.displayTitle)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("\(sceneManager.dimensionName) · \(sceneManager.xrayFilter == .off ? "All" : sceneManager.xrayFilter.rawValue)")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if isDockMaster {
                        Label("+\(dockedChildCount)", systemImage: "crown.fill")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Color.yellow)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.yellow.opacity(0.18), in: Capsule())
                            .help("Master stage — dragging moves \(dockedChildCount) docked window\(dockedChildCount == 1 ? "" : "s") together")
                    }

                    if window.isPositionLocked {
                        Image(systemName: "pin.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.orange)
                    } else if isResizing {
                        Text("Resizing")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.accentColor)
                    } else if let grp = lockGroup {
                        Circle()
                            .fill(grp.color.swiftUIColor)
                            .frame(width: 9, height: 9)
                    }
                }
            }

            Spacer(minLength: 4)

            if !isEditingName {
                Menu {
                    Button {
                        draftName = window.customName ?? window.title
                        isEditingName = true
                    } label: {
                        Label("Rename Stage", systemImage: "pencil")
                    }
                    Button {
                        sceneManager.resetDioramaView()
                    } label: {
                        Label("Reset Tabletop View", systemImage: "scope")
                    }
                    Button(action: onTogglePositionLocked) {
                        Label(
                            window.isPositionLocked ? "Unpin Position & Size" : "Pin Position & Freeze Size",
                            systemImage: window.isPositionLocked ? "lock.open" : "lock.fill"
                        )
                    }
                    Button(action: onCollapseToStatusBar) {
                        Label("Collapse to Status Bar", systemImage: "rectangle.compress.vertical")
                    }
                    if let dock = window.dock {
                        Divider()
                        if let dockMasterTitle {
                            Button {} label: {
                                Label("Master: \(dockMasterTitle)", systemImage: "crown.fill")
                            }
                            .disabled(true)
                        }
                        if dock.edge.isHorizontalNeighbor {
                            Button(action: onMatchNeighborHeight) {
                                Label("Match Neighbor Height", systemImage: "arrow.up.and.down.text.horizontal")
                            }
                            .disabled(window.isPositionLocked)
                        }
                        Button { onAdjustDockSlide(-0.04) } label: {
                            Label(dock.edge.isHorizontalNeighbor ? "Nudge Down" : "Nudge Left", systemImage: dock.edge.isHorizontalNeighbor ? "arrow.down" : "arrow.left")
                        }
                        .disabled(window.isPositionLocked)
                        Button { onAdjustDockSlide(0.04) } label: {
                            Label(dock.edge.isHorizontalNeighbor ? "Nudge Up" : "Nudge Right", systemImage: dock.edge.isHorizontalNeighbor ? "arrow.up" : "arrow.right")
                        }
                        .disabled(window.isPositionLocked)
                        Button(role: .destructive, action: onUndock) {
                            Label("Undock from Neighbor", systemImage: "link.badge.minus")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .background(Color.secondary.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
                .contentShape(.hoverEffect, Circle())
                .hoverEffect(.highlight)
                .help("Tabletop Stage Actions")
                .accessibilityLabel("Tabletop Stage Actions")

                WMHigIconButton(
                    systemImage: "minus",
                    label: "Minimize \(window.displayTitle)",
                    tint: Color.secondary.opacity(0.16),
                    action: onMinimize
                )
            }
        }
        .padding(.horizontal, 12)
        .frame(width: 360, height: 56)
        .clipShape(shape)
        .overlay {
            if let outlineColor {
                shape.strokeBorder(outlineColor, lineWidth: 1.5)
            }
        }
        .glassBackgroundEffect(in: shape)
        .simultaneousGesture(TapGesture().onEnded { onFocus() })
    }
}

/// Observes `WMImageCache.revision` so newly `Duplicate & Lock` / `Pin 3D` WAILA cards flip cleanly from
/// async PNG decode to rendered tooltip the millisecond decoding finishes (never stuck on fallback spinner!).
private struct WMLockedAwareWailaBodyView: View {
    let window: WMWindow
    let snap: InspectResult
    @ObservedObject var cache: WMImageCache
    let isImmersive: Bool
    let onFlyHere: () -> Void
    let onDuplicateAndLock: () -> Void
    let onPinCopyIn3D: () -> Void
    let onRetryValidation: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        let _ = cache.revision
        let hasCachedImg: Bool = {
            guard let key = window.payload.cachedImageKey else { return false }
            return cache.image(forKey: key) != nil || (snap.wailaImage != nil && !(snap.wailaImage?.isEmpty ?? true))
        }()
        VStack(spacing: 10) {
            if hasCachedImg && window.payload.validationError == nil && snap.wailaError == nil,
               let key = window.payload.cachedImageKey {
                WMCachedImageView(cacheKey: key, fallbackBase64: snap.wailaImage, cache: cache)
                    .frame(maxHeight: 216)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
            }
            InspectorCardView(
                result: snap,
                isImmersive: isImmersive,
                isLockedCopy: window.payload.isLockedWaila,
                isLiveAutoUpdate: window.payload.isLiveAutoUpdateEnabled,
                hasExternalCachedImage: hasCachedImg,
                validationError: window.payload.validationError,
                onFlyHere: onFlyHere,
                onDuplicateAndLock: onDuplicateAndLock,
                onPinCopyIn3D: onPinCopyIn3D,
                onRetryValidation: onRetryValidation,
                onDismiss: onDismiss
            )
        }
    }
}

/// Full Machine Alerts window body rendered inside spawned `.alerts` spatial windows.
struct AlertsWindowView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var wm: WMStore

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
                        .frame(minHeight: 44)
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
                                    if bridge.isConnected {
                                        if let cur = sceneManager.inspectedBlock,
                                           (cur.x != alert.x || cur.y != alert.y || cur.z != alert.z) {
                                            sceneManager.setInspectedBlock(nil)
                                        }
                                        bridge.sendInspectRequest(
                                            fx: Float(alert.x) + 0.5,
                                            fy: Float(alert.y) + 0.5,
                                            fz: Float(alert.z) + 0.5,
                                            dim: sceneManager.currentDimension
                                        )
                                        _ = wm.open(.waila)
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
