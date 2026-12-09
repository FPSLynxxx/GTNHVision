import SwiftUI

enum WMHubSection: String, CaseIterable, Identifiable {
    case windows = "Windows"
    case guiMaker = "GUI Maker"
    case presets = "Presets"
    case settings = "Settings"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .windows: return "macwindow.on.rectangle"
        case .guiMaker: return "square.grid.2x2.fill"
        case .presets: return "square.stack.3d.up.fill"
        case .settings: return "slider.horizontal.3"
        }
    }
}

/// visionOS 2.0 `defaultWindowPlacement` helper for positioning the native XROS Control Hub
/// cleanly beside the Tabletop volume rather than overlapping the user's sightline.
enum WMControlHubPlacement {
    static let defaultSize = CGSize(width: 540, height: 700)

    static func placement(in context: WindowPlacementContext, volumeSceneId: String = "TabletopVolume") -> WindowPlacement {
        if let volume = context.windows.first(where: { $0.id == volumeSceneId }) {
            return WindowPlacement(.trailing(volume), size: defaultSize)
        }
        return WindowPlacement(size: defaultSize)
    }
}

/// Native Apple visionOS (XROS) 2D Control Hub Window (`WindowGroup`).
///
/// Built strictly to Apple visionOS Human Interface Guidelines:
/// - Uses the system's native glass window material (ZERO fake dark opaque scrims or hardcoded white/black paint).
/// - Leading `.ornament(attachmentAnchor: .scene(.leading))` for primary navigation tabs.
/// - Bottom `.ornament(attachmentAnchor: .scene(.bottom))` for persistent workspace tools (Undo, Redo, Scale, Hide/Show All).
/// - `≥60 pt` center-to-center gaze spacing (`44 pt` buttons + `16 pt` gaps), `.contentShape(.hoverEffect, ...)`,
///   semantic vibrancy colors (`.primary` / `.secondary`), concentric `16 pt` inner card radii, and `accessibilityReduceMotion`.
struct WMControlHubView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var wm: WMStore
    @EnvironmentObject private var dashboardStore: CustomDashboardStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    @State private var hubInstanceId = UUID()
    @State private var didClaimHubSingleton = false
    @State private var selectedSection: WMHubSection = .windows
    @State private var newPresetName: String = ""
    @State private var renamingPresetId: String? = nil
    @State private var presetRenameDraft: String = ""
    @State private var renamingWindowId: String? = nil
    @State private var windowRenameDraft: String = ""
    @State private var confirmDeletePresetId: String? = nil
    @State private var renamingGroupId: String? = nil
    @State private var groupRenameDraft: String = ""
    @State private var isCreatingLockGroup: Bool = false
    @State private var newGroupName: String = ""
    @State private var newGroupColor: WMGroupColor = .cyan
    @State private var selectedGroupWindowIds: Set<String> = []

    private enum RenameFocusField: Hashable {
        case group(String)
        case window(String)
        case preset(String)
    }
    @FocusState private var renameFocus: RenameFocusField?

    private static let cardCornerRadius: CGFloat = 16

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            // FoV Overflow Prompt (#6): 1-tap repack when scaling pushes windows past ±38° primary FoV
            if wm.exceedsComfortableFov {
                HStack(spacing: 12) {
                    Image(systemName: "viewfinder.trianglebadge.exclamationmark")
                        .foregroundStyle(Color.orange)
                    Text("Windows extend past ±38° comfortable FoV")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button {
                        wm.autoTidy(style: .curvedArc)
                    } label: {
                        Text("Repack to Fit")
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .contentShape(.hoverEffect, Capsule())
                    .hoverEffect(.highlight)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.thinMaterial)
            }
            Divider()
            sectionBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Soft-Delete Undo Toast (#3)
            if let toast = wm.recentToast {
                HStack(spacing: 12) {
                    Text(toast.message)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if toast.canUndo && wm.canUndo {
                        Button {
                            wm.undo()
                            wm.dismissToast()
                        } label: {
                            Text("Undo")
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .contentShape(.hoverEffect, Capsule())
                        .hoverEffect(.highlight)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: selectedSection)
        // Apple HIG visionOS Pattern #1: Leading Tab Bar Ornament
        .ornament(attachmentAnchor: .scene(.leading), contentAlignment: .trailing) {
            leadingTabOrnament
        }
        // Apple HIG visionOS Pattern #2: Bottom Persistent Workspace Toolbar Ornament
        .ornament(attachmentAnchor: .scene(.bottom), contentAlignment: .top) {
            bottomToolbarOrnament
        }
        .onAppear {
            guard sceneManager.claimControlHubInstance(hubInstanceId) else {
                dismissWindow()
                return
            }
            didClaimHubSingleton = true
            HeadsetE2EDriver.shared.registerControlHubActions(
                openWindow: { id in openWindow(id: id) },
                dismissWindow: { id in dismissWindow(id: id) },
                openImmersive: { id in await openImmersiveSpace(id: id) },
                dismissImmersive: {
                    if !sceneManager.isTabletopOpen && !sceneManager.isTabletopOpenRequested {
                        sceneManager.markTabletopOpenRequested()
                        openWindow(id: "TabletopVolume")
                    }
                    await dismissImmersiveSpace()
                }
            )
            // Real visionOS scene-restoration fix: if visionOS restored ControlHub alone
            // (e.g. after a previous 1:1 session dismissed TabletopVolume), auto-restore
            // TabletopVolume after a short grace window so the 3D base is always visible.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                if !sceneManager.isTabletopOpen && !sceneManager.isImmersiveOpen && !sceneManager.isTabletopOpenRequested {
                    sceneManager.markTabletopOpenRequested()
                    openWindow(id: "TabletopVolume")
                }
            }
        }
        .onDisappear {
            if didClaimHubSingleton {
                didClaimHubSingleton = false
                sceneManager.releaseControlHubInstance(hubInstanceId)
            }
        }
    }

    // MARK: - Clean Native Header (Zero Clutter)

    private var headerBar: some View {
        HStack(spacing: 14) {
            Circle()
                .fill(bridge.isConnected ? Color.green : Color.orange)
                .frame(width: 10, height: 10)
                .accessibilityLabel(bridge.isConnected ? "Connected" : "Disconnected")

            VStack(alignment: .leading, spacing: 2) {
                Text("GTNH Control Hub")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.primary)
                Text("\(wm.activeMode == .tabletop ? "Tabletop" : "1:1 Space") · \(wm.openWindows.count) Active Window\(wm.openWindows.count == 1 ? "" : "s")")
                    .font(.callout.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button {
                if let recenter = wm.onRecenterWorkspace {
                    recenter()
                } else {
                    wm.resetWorkspaceAnchor(for: wm.activeMode)
                }
            } label: {
                Label("Recenter", systemImage: "viewfinder")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .help("Recenter orbiting spatial workspace in front of you")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    // MARK: - Leading Navigation Ornament (Apple visionOS HIG)

    private var leadingTabOrnament: some View {
        VStack(spacing: 16) {
            ForEach(WMHubSection.allCases) { sec in
                let isSelected = (selectedSection == sec)
                Button {
                    selectedSection = sec
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: sec.systemImage)
                            .font(.title3.weight(.semibold))
                        Text(sec.rawValue)
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                    .frame(width: 72, height: 60)
                    .background(isSelected ? Color.accentColor.opacity(0.18) : Color.clear, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
                .buttonStyle(.plain)
                .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 20, style: .continuous))
                .hoverEffect(.highlight)
                .help(sec.rawValue)
                .accessibilityLabel(sec.rawValue)
            }

            Divider()
                .frame(width: 44)

            let isImmersive = sceneManager.isImmersiveOpen
            Button {
                toggleImmersiveTabletopSpace()
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: isImmersive ? "cube.fill" : "visionpro")
                        .font(.title3.weight(.semibold))
                    Text(isImmersive ? "Tabletop" : "1:1 Space")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(isImmersive ? Color.orange : Color.indigo)
                .frame(width: 72, height: 60)
                .background(
                    (isImmersive ? Color.orange : Color.indigo).opacity(0.20),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 20, style: .continuous))
            .hoverEffect(.highlight)
            .disabled(sceneManager.isTransitioningSpace)
            .help(isImmersive ? "Switch from 1:1 Immersive Space back to 3D Tabletop" : "Switch from 3D Tabletop to 1:1 Full-Scale Immersive Space")
            .accessibilityLabel(isImmersive ? "Switch to Tabletop Mode" : "Switch to 1:1 Immersive Mode")
        }
        .padding(12)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 32, style: .continuous))
        .padding(.trailing, 18)
    }

    private func toggleImmersiveTabletopSpace() {
        guard !sceneManager.isTransitioningSpace else { return }
        sceneManager.isTransitioningSpace = true
        Task {
            defer { sceneManager.isTransitioningSpace = false }
            if sceneManager.isImmersiveOpen {
                sceneManager.isIntentionalImmersiveDismiss = true
                if !sceneManager.isTabletopOpen && !sceneManager.isTabletopOpenRequested {
                    sceneManager.markTabletopOpenRequested()
                    openWindow(id: "TabletopVolume")
                }
                await dismissImmersiveSpace()
            } else {
                let res = await openImmersiveSpace(id: "FullScaleSpace")
                if case .opened = res {
                    sceneManager.isImmersiveOpen = true
                    dismissWindow(id: "TabletopVolume")
                    sceneManager.isTabletopOpen = false
                }
            }
        }
    }

    // MARK: - Bottom Workspace Toolbar Ornament (Undo/Redo, UI Scale, Hide/Show All)

    private var bottomToolbarOrnament: some View {
        HStack(spacing: 16) {
            WMHigIconButton(
                systemImage: "arrow.uturn.backward",
                label: wm.undoLabel.map { "Undo \($0)" } ?? "Undo",
                tint: Color.secondary.opacity(0.14),
                isDisabled: !wm.canUndo
            ) {
                wm.undo()
            }

            WMHigIconButton(
                systemImage: "arrow.uturn.forward",
                label: wm.redoLabel.map { "Redo \($0)" } ?? "Redo",
                tint: Color.secondary.opacity(0.14),
                isDisabled: !wm.canRedo
            ) {
                wm.redo()
            }

            Divider().frame(height: 28)

            WMHigIconButton(
                systemImage: "minus.magnifyingglass",
                label: "Decrease Spatial UI Scale",
                tint: Color.secondary.opacity(0.14),
                isDisabled: wm.globalUIScale <= 0.71
            ) {
                wm.adjustGlobalUIScale(delta: -0.10)
            }

            Button {
                wm.setGlobalUIScale(1.0)
            } label: {
                Text("\(Int(round(wm.globalUIScale * 100)))%")
                    .font(.callout.monospacedDigit().weight(.bold))
                    .foregroundStyle(.primary)
                    .frame(minWidth: 56, minHeight: 44)
            }
            .buttonStyle(.plain)
            .contentShape(Capsule())
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .help("Reset Spatial UI Scale to 100%")

            WMHigIconButton(
                systemImage: "plus.magnifyingglass",
                label: "Increase Spatial UI Scale",
                tint: Color.secondary.opacity(0.14),
                isDisabled: wm.globalUIScale >= 1.74
            ) {
                wm.adjustGlobalUIScale(delta: 0.10)
            }

            Divider().frame(height: 28)

            Button {
                wm.toggleHideAll()
            } label: {
                Label(wm.areAllHidden ? "Show All" : "Hide All", systemImage: wm.areAllHidden ? "eye.fill" : "eye.slash.fill")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(wm.areAllHidden ? Color.accentColor : Color.secondary.opacity(0.28))
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
            .help(wm.areAllHidden ? "Show all spatial windows and Tabletop stage" : "Temporarily hide all spatial windows (including Tabletop diorama stage)")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .glassBackgroundEffect(in: Capsule())
        .padding(.top, 16)
    }

    @ViewBuilder
    private var sectionBody: some View {
        switch selectedSection {
        case .windows:
            windowsTab
        case .guiMaker:
            WMGuiMakerView()
        case .presets:
            presetsTab
        case .settings:
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sync UI's")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.primary)
                        Text(wm.activeMode == .tabletop
                             ? "Copy current Tabletop UI layout to 1:1 Immersive"
                             : "Copy current 1:1 Immersive UI layout to Tabletop")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button {
                        wm.syncUIsAcrossModes()
                    } label: {
                        Label("Sync UI's", systemImage: "arrow.triangle.2.circlepath")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .contentShape(.hoverEffect, Capsule())
                    .hoverEffect(.highlight)
                    .help("Sync window layout, lock groups, and UI scale between Tabletop and 1:1 Immersive")
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(.thinMaterial)

                Divider()

                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Custom GUI Maker")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.primary)
                        Text("\(dashboardStore.dashboards.count) saved GUI\(dashboardStore.dashboards.count == 1 ? "" : "s") · Build & spawn custom telemetry windows")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button {
                        selectedSection = .guiMaker
                    } label: {
                        Label("Open Maker", systemImage: "square.grid.2x2.fill")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .contentShape(.hoverEffect, Capsule())
                    .hoverEffect(.highlight)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(.thinMaterial)

                Divider()
                ControlPanelView()
            }
        }
    }

    // MARK: - Windows & Spatial Layout Tab

    private var windowsTab: some View {
        let floatingCount = wm.openWindows.filter { $0.presentation == .floating }.count
        return ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) {
                // 1. Spawn & Pop-Out Spatial Windows (`60 pt` comfortable height & generous spacing)
                VStack(alignment: .leading, spacing: 12) {
                    Text("Spawn Spatial Windows")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.secondary)

                    let availableKinds = WMWindowKind.builtInSpawnables.filter { kind in
                        !(wm.activeMode == .immersive && kind == .tabletop)
                    }
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)], spacing: 16) {
                        ForEach(availableKinds) { kind in
                            let isOpen = !wm.areAllHidden && (wm.primaryWindow(kind: kind)?.isVisibleInSpace ?? false)
                            HStack(spacing: 12) {
                                Button {
                                    if wm.areAllHidden {
                                        _ = wm.open(kind)
                                    } else {
                                        wm.toggle(kind)
                                    }
                                } label: {
                                    Label(kind.shortTitle, systemImage: kind.systemImage)
                                        .font(.body.weight(.semibold))
                                        .frame(maxWidth: .infinity, minHeight: 48)
                                }
                                .buttonStyle(.borderedProminent)
                                .buttonBorderShape(.capsule)
                                .tint(isOpen ? Color.accentColor : Color.secondary.opacity(0.22))
                                .contentShape(.hoverEffect, Capsule())
                                .hoverEffect(.highlight)

                                if kind != .tabletop {
                                    WMHigIconButton(
                                        systemImage: "plus",
                                        label: "Pop Out New \(kind.shortTitle) Window",
                                        tint: Color.secondary.opacity(0.18)
                                    ) {
                                        _ = wm.popOut(kind: kind)
                                    }
                                }
                            }
                        }
                    }
                }

                Divider()

                // 2. Auto-Tidy Spatial Arrangements (Primary FoV Arc, Stack, Row, Grid)
                VStack(alignment: .leading, spacing: 12) {
                    Text("Arrange Open Windows")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 12) {
                        ForEach(WMArrangeStyle.allCases) { style in
                            Button {
                                wm.autoTidy(style: style)
                            } label: {
                                Label(style.label, systemImage: style.systemImage)
                                    .font(.callout.weight(.semibold))
                                    .frame(maxWidth: .infinity, minHeight: 46)
                            }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .contentShape(.hoverEffect, Capsule())
                            .hoverEffect(.highlight)
                        }
                    }

                    Toggle("Sync Docked Sibling Resize", isOn: Binding(
                        get: { wm.syncDockedResize },
                        set: { wm.setSyncDockedResize($0) }
                    ))
                        .font(.callout.weight(.semibold))
                        .padding(.top, 4)
                }

                // 2.5 Lock Groups Quick Config + Creator (#4)
                if !wm.lockGroups.isEmpty || floatingCount >= 2 || isCreatingLockGroup {
                    Divider()
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Lock Groups")
                                .font(.headline.weight(.bold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if floatingCount >= 2 || isCreatingLockGroup {
                                Button {
                                    isCreatingLockGroup.toggle()
                                    if !isCreatingLockGroup {
                                        selectedGroupWindowIds.removeAll()
                                        newGroupName = ""
                                    }
                                } label: {
                                    Label(isCreatingLockGroup ? "Cancel" : "New Group", systemImage: isCreatingLockGroup ? "xmark" : "link.badge.plus")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 12)
                                        .frame(minHeight: 44)
                                }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                                .contentShape(.hoverEffect, Capsule())
                                .hoverEffect(.highlight)
                            }
                        }

                        if isCreatingLockGroup {
                            let groupableWindows = wm.openWindows.filter { $0.presentation == .floating }
                            let validPickedIds = selectedGroupWindowIds.filter { pid in groupableWindows.contains { $0.id == pid } }
                            VStack(alignment: .leading, spacing: 10) {
                                TextField("Group name (e.g. Factory Ops)", text: $newGroupName)
                                    .textFieldStyle(.roundedBorder)
                                ForEach(groupableWindows) { w in
                                    let picked = validPickedIds.contains(w.id)
                                    Button {
                                        if picked { selectedGroupWindowIds.remove(w.id) }
                                        else { selectedGroupWindowIds.insert(w.id) }
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                                                .foregroundStyle(picked ? Color.accentColor : Color.secondary)
                                            Text(w.displayTitle)
                                                .font(.callout.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 10)
                                        .frame(minHeight: 44)
                                        .background(picked ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .hoverEffect(.highlight)
                                }
                                HStack(spacing: 10) {
                                    ForEach(WMGroupColor.allCases) { c in
                                        Button { newGroupColor = c } label: {
                                            Circle()
                                                .fill(c.swiftUIColor)
                                                .frame(width: 22, height: 22)
                                                .overlay(Circle().strokeBorder(Color.primary, lineWidth: newGroupColor == c ? 2.5 : 0))
                                                .frame(width: 44, height: 44)
                                        }
                                        .buttonStyle(.plain)
                                        .contentShape(Circle())
                                        .contentShape(.hoverEffect, Circle())
                                        .hoverEffect(.highlight)
                                        .help("Set new group color to \(c.label)")
                                    }
                                    Spacer()
                                    Button {
                                        let trimmed = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
                                        _ = wm.lockWindowsTogether(
                                            Array(validPickedIds),
                                            name: trimmed.isEmpty ? nil : trimmed,
                                            color: newGroupColor
                                        )
                                        selectedGroupWindowIds.removeAll()
                                        newGroupName = ""
                                        isCreatingLockGroup = false
                                    } label: {
                                        Text("Lock \(validPickedIds.count)")
                                            .frame(minHeight: 44)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .buttonBorderShape(.capsule)
                                    .contentShape(.hoverEffect, Capsule())
                                    .hoverEffect(.highlight)
                                    .disabled(validPickedIds.count < 2)
                                }
                            }
                            .padding(12)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Self.cardCornerRadius, style: .continuous))
                        }

                        ForEach(wm.lockGroups) { grp in
                            lockGroupCard(grp)
                        }
                    }
                }

                Divider()

                // 3. Active & Minimized Windows List
                VStack(alignment: .leading, spacing: 12) {
                    Text("Active & Minimized Windows (\(wm.openWindows.count))")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.secondary)

                    if wm.openWindows.isEmpty {
                        Text("No spatial windows are open. Select any panel above to spawn or pop out a window.")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(wm.openWindows) { win in
                            activeWindowRow(win)
                        }
                    }
                }
            }
            .padding(20)
        }
        .onChange(of: floatingCount) { _, newCount in
            if newCount < 2 && isCreatingLockGroup {
                isCreatingLockGroup = false
                selectedGroupWindowIds.removeAll()
                newGroupName = ""
            }
        }
    }

    private func lockGroupCard(_ grp: WMLockGroup) -> some View {
        let members = wm.windows.filter { $0.lockGroupId == grp.id && $0.isOpen }
        let allPinned = !members.isEmpty && members.allSatisfy(\.isPositionLocked)
        let allMinimized = !members.isEmpty && members.allSatisfy(\.isMinimized)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Circle()
                    .fill(grp.color.swiftUIColor)
                    .frame(width: 12, height: 12)
                if renamingGroupId == grp.id {
                    TextField("Group Name", text: $groupRenameDraft)
                        .textFieldStyle(.roundedBorder)
                        .focused($renameFocus, equals: .group(grp.id))
                        .onAppear {
                            Task { @MainActor in renameFocus = .group(grp.id) }
                        }
                        .onSubmit {
                            wm.renameLockGroup(id: grp.id, to: groupRenameDraft)
                            renamingGroupId = nil
                        }
                    WMHigIconButton(systemImage: "checkmark", label: "Save Group Name", tint: Color.accentColor.opacity(0.22), foreground: Color.accentColor) {
                        wm.renameLockGroup(id: grp.id, to: groupRenameDraft)
                        renamingGroupId = nil
                    }
                    WMHigIconButton(systemImage: "xmark", label: "Cancel Rename", tint: Color.secondary.opacity(0.16)) {
                        renamingGroupId = nil
                    }
                } else {
                    Text("\(grp.name) (\(members.count))")
                        .font(.body.weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    WMHigIconButton(systemImage: "pencil", label: "Rename \(grp.name)", tint: Color.secondary.opacity(0.14)) {
                        groupRenameDraft = grp.name
                        renamingGroupId = grp.id
                    }
                    WMHigIconButton(systemImage: "macwindow", label: "Focus \(grp.name)", tint: Color.secondary.opacity(0.14)) {
                        wm.focusLockGroup(id: grp.id)
                    }
                }
            }
            HStack(spacing: 10) {
                ForEach(WMGroupColor.allCases) { color in
                    Button {
                        wm.setLockGroupColor(id: grp.id, color: color)
                    } label: {
                        Circle()
                            .fill(color.swiftUIColor)
                            .frame(width: 22, height: 22)
                            .overlay(Circle().strokeBorder(Color.primary, lineWidth: grp.color == color ? 2.5 : 0))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .contentShape(Circle())
                    .contentShape(.hoverEffect, Circle())
                    .hoverEffect(.highlight)
                    .help("Set group color to \(color.label)")
                }
                Spacer(minLength: 4)
                Button {
                    wm.setLockGroupPositionLocked(id: grp.id, locked: !allPinned)
                } label: {
                    Text(allPinned ? "Unpin" : "Pin")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                Button {
                    wm.setLockGroupMinimized(id: grp.id, minimized: !allMinimized)
                } label: {
                    Text(allMinimized ? "Show" : "Hide")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                Button(role: .destructive) {
                    wm.ungroupAll(id: grp.id)
                } label: {
                    Text("Ungroup")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Self.cardCornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Self.cardCornerRadius, style: .continuous).strokeBorder(grp.color.swiftUIColor.opacity(0.45), lineWidth: 1.2))
    }

    private func activeWindowRow(_ win: WMWindow) -> some View {
        HStack(spacing: 16) {
            Image(systemName: win.payload.isLockedWaila ? "lock.fill" : win.kind.systemImage)
                .font(.title3.weight(.semibold))
                .foregroundStyle(win.isMinimized ? Color.secondary : Color.accentColor)
                .accessibilityHidden(true)

            if renamingWindowId == win.id {
                TextField("Custom Window Name", text: $windowRenameDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.weight(.medium))
                    .focused($renameFocus, equals: .window(win.id))
                    .onAppear {
                        Task { @MainActor in renameFocus = .window(win.id) }
                    }
                    .onSubmit {
                        wm.renameWindow(id: win.id, name: windowRenameDraft)
                        renamingWindowId = nil
                    }
                WMHigIconButton(systemImage: "checkmark", label: "Save Name", tint: Color.accentColor.opacity(0.22), foreground: Color.accentColor) {
                    wm.renameWindow(id: win.id, name: windowRenameDraft)
                    renamingWindowId = nil
                }
                WMHigIconButton(systemImage: "xmark", label: "Cancel Rename", tint: Color.secondary.opacity(0.16)) {
                    renamingWindowId = nil
                }
            } else {
                let isMaster = wm.isDockMaster(id: win.id)
                let dockedChildren = isMaster ? wm.dockedDescendantCount(for: win.id) : 0
                let masterTitle = win.dock != nil ? wm.dockMasterWindow(for: win.id)?.displayTitle : nil
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(win.displayTitle)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if isMaster {
                            Label("Master", systemImage: "crown.fill")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(Color.yellow)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.yellow.opacity(0.18), in: Capsule())
                        }
                    }
                    let dockTag: String = isMaster
                        ? " · Master (+\(dockedChildren) docked)"
                        : (win.dock != nil ? " · Docked → \(masterTitle ?? "Master")" : "")
                    Text("\(win.presentation.label)\(win.isMinimized ? " · Minimized" : "")\(dockTag)")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                // Spacious 60 pt center-to-center controls (`44 pt` button + `16 pt` spacing)
                Menu {
                    Button {
                        wm.focus(id: win.id)
                    } label: {
                        Label("Bring to Front", systemImage: "macwindow")
                    }
                    Button {
                        windowRenameDraft = win.customName ?? win.title
                        renamingWindowId = win.id
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }
                    if win.kind != .tabletop {
                        Button {
                            _ = wm.duplicateWindow(id: win.id)
                        } label: {
                            Label("Duplicate Window", systemImage: "plus.square.on.square")
                        }
                    }
                    if win.presentation != .floating {
                        Button {
                            wm.setPresentation(id: win.id, mode: .floating)
                        } label: {
                            Label("Float in Workspace", systemImage: "macwindow.badge.plus")
                        }
                    }
                    if win.lockGroupId != nil {
                        Button {
                            wm.unlockFromGroup(id: win.id)
                        } label: {
                            Label("Remove from Lock Group", systemImage: "link.badge.minus")
                        }
                    }
                    Button {
                        if win.isMinimized { wm.restore(id: win.id) } else { wm.minimize(id: win.id) }
                    } label: {
                        Label(win.isMinimized ? "Restore" : "Minimize", systemImage: win.isMinimized ? "arrow.up.left.and.arrow.down.right" : "minus")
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
                .help("Actions for \(win.displayTitle)")
                .accessibilityLabel("Actions for \(win.displayTitle)")

                WMHigIconButton(
                    systemImage: "xmark",
                    label: win.isPopOutInstance ? "Delete \(win.displayTitle)" : "Close \(win.displayTitle)",
                    tint: Color.red.opacity(0.16),
                    role: .destructive
                ) {
                    wm.close(id: win.id)
                }
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Self.cardCornerRadius, style: .continuous))
    }

    // MARK: - Presets Tab (Save, Load, Rename, Delete)

    private var presetsTab: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    TextField("Preset name (e.g. Power Ops)", text: $newPresetName)
                        .textFieldStyle(.roundedBorder)
                        .font(.body.weight(.medium))
                        .onSubmit {
                            _ = wm.savePreset(named: newPresetName)
                            newPresetName = ""
                        }
                    Button {
                        _ = wm.savePreset(named: newPresetName)
                        newPresetName = ""
                    } label: {
                        Text("Save Preset")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .contentShape(.hoverEffect, Capsule())
                    .hoverEffect(.highlight)
                }

                Divider()

                if wm.presets.isEmpty {
                    Text("No saved presets yet. Arrange your spatial windows, then save a preset above.")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 12)
                } else {
                    ForEach(wm.presets) { preset in
                        HStack(spacing: 16) {
                            if renamingPresetId == preset.id {
                                TextField("Rename Preset", text: $presetRenameDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.body.weight(.medium))
                                    .focused($renameFocus, equals: .preset(preset.id))
                                    .onAppear {
                                        Task { @MainActor in renameFocus = .preset(preset.id) }
                                    }
                                    .onSubmit {
                                        wm.renamePreset(id: preset.id, to: presetRenameDraft)
                                        renamingPresetId = nil
                                    }
                                WMHigIconButton(systemImage: "checkmark", label: "Save Preset Name", tint: Color.accentColor.opacity(0.22), foreground: Color.accentColor) {
                                    wm.renamePreset(id: preset.id, to: presetRenameDraft)
                                    renamingPresetId = nil
                                }
                                WMHigIconButton(systemImage: "xmark", label: "Cancel Rename", tint: Color.secondary.opacity(0.16)) {
                                    renamingPresetId = nil
                                }
                            } else {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(preset.name)
                                        .font(.body.weight(.bold))
                                        .foregroundStyle(.primary)
                                    Text("\(preset.mode == .tabletop ? "Tabletop" : "1:1") · \(preset.snapshot.windows.filter(\.isOpen).count) open · \(Int(round(preset.snapshot.globalUIScale * 100)))%")
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Button {
                                    _ = wm.loadPreset(id: preset.id)
                                } label: {
                                    Text("Load")
                                        .font(.callout.weight(.semibold))
                                        .padding(.horizontal, 16)
                                        .frame(minHeight: 44)
                                }
                                .buttonStyle(.borderedProminent)
                                .buttonBorderShape(.capsule)
                                .contentShape(.hoverEffect, Capsule())
                                .hoverEffect(.highlight)

                                if confirmDeletePresetId == preset.id {
                                    Button(role: .destructive) {
                                        wm.deletePreset(id: preset.id)
                                        confirmDeletePresetId = nil
                                    } label: {
                                        Text("Delete")
                                            .frame(minHeight: 44)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .buttonBorderShape(.capsule)
                                    .tint(Color.red)
                                    .contentShape(.hoverEffect, Capsule())
                                    .hoverEffect(.highlight)

                                    WMHigIconButton(
                                        systemImage: "xmark",
                                        label: "Cancel Delete",
                                        tint: Color.secondary.opacity(0.16)
                                    ) {
                                        confirmDeletePresetId = nil
                                    }
                                } else {
                                    WMHigIconButton(
                                        systemImage: "pencil",
                                        label: "Rename \(preset.name)",
                                        tint: Color.secondary.opacity(0.14)
                                    ) {
                                        presetRenameDraft = preset.name
                                        renamingPresetId = preset.id
                                    }

                                    WMHigIconButton(
                                        systemImage: "trash",
                                        label: "Delete \(preset.name)",
                                        tint: Color.red.opacity(0.16),
                                        role: .destructive
                                    ) {
                                        confirmDeletePresetId = preset.id
                                    }
                                }
                            }
                        }
                        .padding(14)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Self.cardCornerRadius, style: .continuous))
                    }
                }
            }
            .padding(20)
        }
    }
}

/// 1:1 Immersive Space Safety Escape Hatch (#5):
/// Mounted gently in lower-peripheral view inside `ImmersiveSpace` so the user can ALWAYS summon
/// the native XROS Control Hub or exit back to Tabletop even if all 2D windows were closed.
struct WMImmersiveEscapePillView: View {
    @ObservedObject var wm: WMStore
    @EnvironmentObject private var sceneManager: SceneManager

    var body: some View {
        HStack(spacing: 16) {
            Button {
                wm.onSummonControlHub?()
            } label: {
                Label("Open Control Hub", systemImage: "slider.horizontal.3")
                    .font(.body.weight(.semibold))
                    .padding(.horizontal, 18)
                    .frame(minHeight: 48)
                    .contentShape(Capsule())
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .contentShape(Capsule())
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)

            Button {
                wm.onExitImmersiveToTabletop?()
            } label: {
                Label("Exit to Tabletop", systemImage: "arrow.down.right.and.arrow.up.left")
                    .font(.body.weight(.semibold))
                    .padding(.horizontal, 18)
                    .frame(minHeight: 48)
                    .contentShape(Capsule())
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .disabled(sceneManager.isTransitioningSpace)
            .contentShape(Capsule())
            .contentShape(.hoverEffect, Capsule())
            .hoverEffect(.highlight)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .glassBackgroundEffect(in: Capsule())
    }
}
