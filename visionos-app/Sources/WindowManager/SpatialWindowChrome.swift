import SwiftUI

/// Native Apple visionOS HIG Liquid Glass window chrome:
/// - Authentic translucent `.glassBackgroundEffect` (restrained subtle scrim, never heavy opaque paint)
/// - Generous `44pt` circular/capsule gaze-pinch buttons with comfortable `10–12pt` spacing & `.hoverEffect(.highlight)`
/// - Locked WAILA badge (`🔒 Locked`) for independent duplicated machine cards
/// - True compact `58pt` single-row HUD capsule mode when pinned to `.statusBar`
struct SpatialWindowChrome<Content: View, CompactContent: View>: View {
    let window: SpatialWindow
    let tabMembers: [SpatialWindow]
    let activeTabId: String
    let isResizing: Bool
    let snapHighlightEdge: DockEdge?
    let isTabMergeTarget: Bool
    let onSelectTab: (String) -> Void
    let onDetachTab: (String) -> Void
    let onMinimize: () -> Void
    let onClose: () -> Void
    let onUndock: () -> Void
    let onCyclePin: () -> Void
    let onRename: (String) -> Void
    var onToggleLiveRefresh: (() -> Void)? = nil
    var onFocus: (() -> Void)? = nil
    @ViewBuilder let compactContent: () -> CompactContent
    @ViewBuilder let content: () -> Content

    @State private var isEditingTitle: Bool = false
    @State private var draftTitle: String = ""

    var body: some View {
        if window.pinMode == .statusBar {
            compactHudCapsule
        } else {
            fullWindowCard
        }
    }

    private var compactHudCapsule: some View {
        HStack(spacing: 12) {
            compactContent()
            unpinHudButton
        }
        .padding(.horizontal, 16)
        .frame(width: window.displayBaseWidthPt, height: SpatialWindow.compactHudHeightPt, alignment: .leading)
        .background(Color.black.opacity(0.24))
        .clipShape(Capsule())
        .overlay(
            Capsule().strokeBorder(Color.cyan.opacity(0.50), lineWidth: 1.4)
        )
        .glassBackgroundEffect(in: Capsule())
        .simultaneousGesture(TapGesture().onEnded { onFocus?() })
    }

    private var unpinHudButton: some View {
        Button(action: onCyclePin) {
            Image(systemName: "pin.slash.fill")
                .font(.callout.bold())
                .foregroundStyle(Color.cyan)
                .frame(width: 44, height: 44)
                .background(Color.cyan.opacity(0.18), in: Circle())
        }
        .buttonStyle(.plain)
        .contentShape(Circle())
        .hoverEffect(.highlight)
        .help("Unpin from HUD Status Bar")
    }

    private var fullWindowCard: some View {
        let corner = RoundedRectangle(cornerRadius: 28, style: .continuous)
        let strokeColor: Color = isTabMergeTarget
            ? Color.cyan
            : (window.validationError != nil
               ? Color.red.opacity(0.85)
               : (window.isLockedCopy
                  ? Color.cyan.opacity(0.65)
                  : (window.isPoppedDashboard
                     ? Color.indigo.opacity(0.70)
                     : (window.dockedTo != nil ? Color.cyan.opacity(0.55) : Color.white.opacity(0.20)))))
        let strokeWidth: CGFloat = isTabMergeTarget ? 3.0 : (window.validationError != nil || window.isLockedCopy || window.isPoppedDashboard || window.dockedTo != nil ? 1.8 : 1.0)

        return VStack(spacing: 0) {
            titleBar

            Divider()
                .overlay(Color.white.opacity(0.16))

            content()
                .frame(width: window.baseSize.width, height: window.baseSize.height, alignment: .topLeading)
                .clipped()
        }
        .frame(width: window.baseSize.width, height: window.totalBaseHeightPt, alignment: .topLeading)
        .background(Color.black.opacity(0.24))
        .overlay {
            if let edge = snapHighlightEdge {
                snapEdgeBorder(edge: edge)
            }
        }
        .overlay(alignment: .center) {
            if isTabMergeTarget {
                tabMergeBadge
            }
        }
        .clipShape(corner)
        .overlay(corner.strokeBorder(strokeColor, lineWidth: strokeWidth))
        .glassBackgroundEffect(in: corner)
        .simultaneousGesture(TapGesture().onEnded { onFocus?() })
    }

    private var titleBar: some View {
        HStack(spacing: 10) {
            if tabMembers.count > 1 {
                tabStrip
            } else {
                singleTitleHeader
            }

            Spacer(minLength: 6)

            if isResizing {
                Text("\(Int(round(window.userScale * 100)))%")
                    .font(.caption.monospacedDigit().bold())
                    .foregroundStyle(Color.cyan)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.45), in: Capsule())
            }

            pinButton
            if !window.isLockedCopy {
                minimizeButton
            }
            closeButton
        }
        .padding(.horizontal, 14)
        .frame(width: window.baseSize.width, height: SpatialWindow.titleBarHeightPt)
        .background(Color.white.opacity(0.05))
    }

    private var singleTitleHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: window.validationError != nil ? "exclamationmark.triangle.fill" : (window.isLockedCopy ? "lock.fill" : window.kind.systemImage))
                .font(.callout.bold())
                .foregroundStyle(window.validationError != nil ? Color.red : Color.cyan)

            if isEditingTitle {
                TextField("Custom Name", text: $draftTitle)
                    .textFieldStyle(.roundedBorder)
                    .font(.subheadline)
                    .frame(minWidth: 110, maxWidth: 190)
                    .onSubmit {
                        onRename(draftTitle)
                        isEditingTitle = false
                    }

                Button {
                    onRename(draftTitle)
                    isEditingTitle = false
                } label: {
                    Image(systemName: "checkmark")
                        .font(.callout.bold())
                        .foregroundStyle(Color.black)
                        .frame(width: 40, height: 40)
                        .background(Color.cyan, in: Circle())
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
                .hoverEffect(.highlight)
                .help("Save custom name")

                Button {
                    isEditingTitle = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.callout.bold())
                        .foregroundStyle(Color.white)
                        .frame(width: 40, height: 40)
                        .background(Color.white.opacity(0.16), in: Circle())
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
                .hoverEffect(.highlight)
                .help("Cancel rename")
            } else {
                Text(window.displayTitle)
                    .font(.headline)
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
                    .layoutPriority(1)

                Button {
                    draftTitle = window.customTitle ?? window.title
                    isEditingTitle = true
                } label: {
                    Image(systemName: "pencil")
                        .font(.caption.bold())
                        .foregroundStyle(Color.white.opacity(0.82))
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.11), in: Circle())
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
                .hoverEffect(.highlight)
                .help("Rename element")

                if window.validationError != nil {
                    Text("Invalid")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.red, in: Capsule())
                        .fixedSize()
                } else if window.isLockedCopy {
                    Button {
                        onToggleLiveRefresh?()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: window.isLiveRefreshEnabled ? "dot.radiowaves.left.and.right" : "snowflake")
                                .font(.system(size: 10, weight: .bold))
                            Text(window.isLiveRefreshEnabled ? "Live" : "Frozen")
                                .font(.caption2.bold())
                        }
                        .foregroundStyle(window.isLiveRefreshEnabled ? Color.black : Color.white.opacity(0.85))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            window.isLiveRefreshEnabled ? Color.green.opacity(0.92) : Color.white.opacity(0.18),
                            in: Capsule()
                        )
                        .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .contentShape(Capsule())
                    .hoverEffect(.highlight)
                    .help(window.isLiveRefreshEnabled ? "Auto-refreshing live WAILA — tap to freeze" : "Frozen snapshot — tap for live auto-refresh")
                } else if window.isPoppedDashboard {
                    Text("Custom")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.indigo.opacity(0.85), in: Capsule())
                        .fixedSize()
                }

                if window.dockedTo != nil {
                    Button(action: onUndock) {
                        Image(systemName: "link")
                            .font(.caption.bold())
                            .foregroundStyle(Color.cyan)
                            .frame(width: 34, height: 34)
                            .background(Color.cyan.opacity(0.18), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .contentShape(Circle())
                    .hoverEffect(.highlight)
                    .help("Undock window")
                }
            }
        }
    }

    private var tabStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(tabMembers) { member in
                    let isSelected = member.id == activeTabId
                    HStack(spacing: 4) {
                        Button {
                            onSelectTab(member.id)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: member.kind.systemImage)
                                    .font(.caption.bold())
                                Text(member.customTitle ?? (member.isPoppedDashboard ? member.title : member.kind.shortTitle))
                                    .font(.subheadline.bold())
                                    .lineLimit(1)
                            }
                            .foregroundStyle(isSelected ? Color.black : Color.white.opacity(0.9))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 40)
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)

                        if member.id != window.id {
                            Button {
                                onDetachTab(member.id)
                            } label: {
                                Image(systemName: "arrow.up.forward.square")
                                    .font(.caption.bold())
                                    .foregroundStyle(isSelected ? Color.black.opacity(0.8) : Color.cyan)
                                    .frame(width: 34, height: 34)
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                            .help("Pop tab out")
                        }
                    }
                    .background(isSelected ? Color.cyan : Color.white.opacity(0.14), in: Capsule())
                }
            }
        }
    }

    private var tabMergeBadge: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.stack.fill")
            Text("Drop to Stack as Tab")
                .font(.subheadline.bold())
        }
        .foregroundStyle(Color.black)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.cyan, in: Capsule())
        .shadow(color: Color.cyan.opacity(0.45), radius: 10)
    }

    private var pinButton: some View {
        let isFloating = window.pinMode == .floating
        return Button(action: onCyclePin) {
            HStack(spacing: 5) {
                Image(systemName: window.pinMode.systemImage)
                    .font(.callout.bold())
                if !isFloating {
                    Text(window.pinMode.label)
                        .font(.caption.bold())
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .foregroundStyle(isFloating ? Color.white : Color.black)
            .padding(.horizontal, isFloating ? 11 : 12)
            .frame(minWidth: 44, minHeight: 44)
            .background(isFloating ? Color.white.opacity(0.14) : Color.cyan, in: Capsule())
        }
        .buttonStyle(.plain)
        .contentShape(Capsule())
        .hoverEffect(.highlight)
        .help("Pin to Status Bar HUD or 3D World Object")
    }

    private var minimizeButton: some View {
        Button(action: onMinimize) {
            Image(systemName: "minus")
                .font(.callout.bold())
                .foregroundStyle(Color.white)
                .frame(width: 44, height: 44)
                .background(Color.white.opacity(0.14), in: Circle())
        }
        .buttonStyle(.plain)
        .contentShape(Circle())
        .hoverEffect(.highlight)
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.callout.bold())
                .foregroundStyle(Color.white)
                .frame(width: 44, height: 44)
                .background(Color.red.opacity(0.35), in: Circle())
        }
        .buttonStyle(.plain)
        .contentShape(Circle())
        .hoverEffect(.highlight)
    }

    private func resizeCornerCue(isRight: Bool) -> some View {
        CornerArcShape(isRight: isRight)
            .stroke(
                isResizing ? Color.cyan : Color.white.opacity(0.50),
                style: StrokeStyle(lineWidth: 3.0, lineCap: .round)
            )
            .frame(width: 20, height: 20)
            .padding(9)
    }

    @ViewBuilder
    private func snapEdgeBorder(edge: DockEdge) -> some View {
        let glow = Color.cyan
        switch edge {
        case .left:
            HStack { Rectangle().fill(glow).frame(width: 6); Spacer() }
        case .right:
            HStack { Spacer(); Rectangle().fill(glow).frame(width: 6) }
        case .top:
            VStack { Rectangle().fill(glow).frame(height: 6); Spacer() }
        case .bottom:
            VStack { Spacer(); Rectangle().fill(glow).frame(height: 6) }
        }
    }
}

private struct CornerArcShape: Shape {
    let isRight: Bool

    func path(in rect: CGRect) -> Path {
        var p = Path()
        if isRight {
            p.move(to: CGPoint(x: rect.minX + 3, y: rect.maxY - 1))
            p.addQuadCurve(
                to: CGPoint(x: rect.maxX - 1, y: rect.minY + 3),
                control: CGPoint(x: rect.maxX - 1, y: rect.maxY - 1)
            )
        } else {
            p.move(to: CGPoint(x: rect.maxX - 3, y: rect.maxY - 1))
            p.addQuadCurve(
                to: CGPoint(x: rect.minX + 1, y: rect.minY + 3),
                control: CGPoint(x: rect.minX + 1, y: rect.maxY - 1)
            )
        }
        return p
    }
}

/// Floating Apple HIG Spatial Dock ornament with generous 44pt capsule targets & comfortable spacing.
struct SpatialDockPillView: View {
    @ObservedObject var windowManager: SpatialWindowManager
    @ObservedObject var bridge: BridgeClient
    @ObservedObject var profiler: PerfProfiler
    @ObservedObject var sceneManager: SceneManager

    var body: some View {
        HStack(spacing: 12) {
            statusReadout

            Divider()
                .frame(height: 24)
                .overlay(Color.white.opacity(0.24))

            windowToggleButtons

            Divider()
                .frame(height: 24)
                .overlay(Color.white.opacity(0.24))

            globalScaleControl

            hideAllButton

            if !windowManager.pinnedCopies.isEmpty {
                pinnedCountMenu
            }

            if windowManager.onRecenterWorkspace != nil {
                recenterButton
            }

            autoTidyButton
            presetsMenu
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .glassBackgroundEffect(in: Capsule())
    }

    private var statusReadout: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(bridge.isConnected ? Color.green : (bridge.isReconnecting ? Color.yellow : Color.orange))
                .frame(width: 10, height: 10)

            Text(bridge.isReconnecting ? "Sync…" : String(format: "%.0f fps", profiler.fps))
                .font(.subheadline.monospacedDigit().bold())
                .foregroundStyle(bridge.isReconnecting ? Color.yellow : Color.white.opacity(0.90))
        }
    }

    private var windowToggleButtons: some View {
        ForEach(SpatialWindowKind.allCases) { kind in
            let win = windowManager.window(kind: kind)
            let isVisible = (win?.isVisibleInSpace ?? false) || (win?.tabParentId != nil)
            let isMin = (win?.isOpen ?? false) && (win?.isMinimized ?? false)
            let alertCount = (kind == .alerts) ? sceneManager.alertBeacons.count : 0

            Button {
                windowManager.toggle(kind)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: kind.systemImage)
                        .font(.callout.bold())
                    Text(kind.shortTitle)
                        .font(.subheadline.bold())
                        .lineLimit(1)
                        .fixedSize()
                    if alertCount > 0 {
                        Text("\(alertCount)")
                            .font(.caption.monospacedDigit().bold())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.orange, in: Capsule())
                    } else if isMin {
                        Circle()
                            .fill(Color.cyan)
                            .frame(width: 7, height: 7)
                    }
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(isVisible ? Color.blue.opacity(0.85) : (isMin ? Color.cyan.opacity(0.38) : Color.gray.opacity(0.32)))
            .hoverEffect(.highlight)
        }
    }

    private var globalScaleControl: some View {
        HStack(spacing: 4) {
            Button {
                windowManager.adjustGlobalScale(delta: -0.10)
            } label: {
                Image(systemName: "minus")
                    .font(.callout.bold())
                    .foregroundStyle(Color.white)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .disabled(windowManager.globalUIScale <= 0.76)
            .hoverEffect(.highlight)
            .help("Decrease global UI & text scale")

            Button {
                windowManager.resetGlobalScale()
            } label: {
                Text("\(Int(round(windowManager.globalUIScale * 100)))%")
                    .font(.subheadline.monospacedDigit().bold())
                    .foregroundStyle(abs(windowManager.globalUIScale - 1.0) > 0.01 ? Color.cyan : Color.white.opacity(0.92))
                    .frame(minWidth: 52, minHeight: 44)
            }
            .buttonStyle(.plain)
            .contentShape(Capsule())
            .hoverEffect(.highlight)
            .help("Reset global UI scale to 100%")

            Button {
                windowManager.adjustGlobalScale(delta: 0.10)
            } label: {
                Image(systemName: "plus")
                    .font(.callout.bold())
                    .foregroundStyle(Color.white)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .disabled(windowManager.globalUIScale >= 1.59)
            .hoverEffect(.highlight)
            .help("Increase global UI & text scale for readability")
        }
    }

    private var hideAllButton: some View {
        let hidden = windowManager.areAllElementsHidden
        return Button {
            windowManager.toggleHideAllElements()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: hidden ? "eye.fill" : "eye.slash.fill")
                    .font(.callout.bold())
                Text(hidden ? "Show All" : "Hide All")
                    .font(.subheadline.bold())
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(hidden ? Color.black : Color.white)
            .padding(.horizontal, 13)
            .frame(minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .tint(hidden ? Color.cyan : Color.white.opacity(0.18))
        .hoverEffect(.highlight)
        .help(hidden ? "Show all hidden UI elements" : "Hide all UI elements except this taskbar")
    }

    private var pinnedCountMenu: some View {
        Menu {
            ForEach(windowManager.pinnedCopies) { copy in
                if let snap = copy.pinnedInspectSnapshot {
                    Button {
                        sceneManager.teleportTo(x: snap.x, y: snap.y, z: snap.z)
                    } label: {
                        Label("Teleport To \(copy.displayTitle)", systemImage: "location.fill")
                    }
                }
                Button(role: .destructive) {
                    windowManager.close(id: copy.id)
                } label: {
                    Label(
                        copy.validationError != nil ? "Remove Invalid: \(copy.displayTitle)" : "Close \(copy.displayTitle)",
                        systemImage: copy.validationError != nil ? "exclamationmark.triangle.fill" : "xmark.circle"
                    )
                }
            }
            Divider()
            Button(role: .destructive) {
                windowManager.clearAllPinnedCopies()
            } label: {
                Label("Close All Locked WAILA Cards", systemImage: "trash")
            }
        } label: {
            let hasInvalid = windowManager.pinnedCopies.contains { $0.validationError != nil }
            HStack(spacing: 6) {
                Image(systemName: hasInvalid ? "exclamationmark.triangle.fill" : "lock.fill")
                    .font(.callout.bold())
                Text("\(windowManager.pinnedCopies.count)")
                    .font(.subheadline.monospacedDigit().bold())
            }
            .foregroundStyle(hasInvalid ? Color.orange : Color.cyan)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .hoverEffect(.highlight)
        .help("Manage persisted locked WAILA cards")
    }

    private var recenterButton: some View {
        Button {
            windowManager.onRecenterWorkspace?()
        } label: {
            Image(systemName: "viewfinder")
                .font(.callout.bold())
                .foregroundStyle(Color.cyan)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .hoverEffect(.highlight)
        .help("Recenter UI in front of you")
    }

    private var autoTidyButton: some View {
        Button {
            windowManager.autoTidyVisibleWindows()
        } label: {
            Image(systemName: "sparkles")
                .font(.callout.bold())
                .foregroundStyle(Color.cyan)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .hoverEffect(.highlight)
        .help("Auto-Tidy all open windows into a balanced curved arc")
    }

    private var presetsMenu: some View {
        Menu {
            Button {
                windowManager.autoTidyVisibleWindows()
            } label: {
                Label("Auto-Tidy Arc", systemImage: "sparkles")
            }
            Divider()
            ForEach(SpatialLayoutPreset.allCases) { preset in
                Button {
                    windowManager.applyPreset(preset)
                } label: {
                    Label(preset.label, systemImage: preset.systemImage)
                }
            }
        } label: {
            Image(systemName: "rectangle.3.group")
                .font(.callout.bold())
                .foregroundStyle(Color.white.opacity(0.92))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .hoverEffect(.highlight)
        .help("Workspace layout presets")
    }
}
