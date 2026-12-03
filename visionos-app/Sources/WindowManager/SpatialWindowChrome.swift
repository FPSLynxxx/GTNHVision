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
    @ViewBuilder let compactContent: () -> CompactContent
    @ViewBuilder let content: () -> Content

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
            : (window.isLockedCopy
               ? Color.cyan.opacity(0.65)
               : (window.dockedTo != nil ? Color.cyan.opacity(0.55) : Color.white.opacity(0.20)))
        let strokeWidth: CGFloat = isTabMergeTarget ? 3.0 : (window.isLockedCopy || window.dockedTo != nil ? 1.8 : 1.0)

        return VStack(spacing: 0) {
            titleBar

            Divider()
                .overlay(Color.white.opacity(0.16))

            content()
                .frame(width: window.baseSize.width, height: window.baseSize.height, alignment: .topLeading)
                .clipped()
        }
        .frame(width: window.baseSize.width, height: window.totalBaseHeightPt, alignment: .topLeading)
        .background(Color.black.opacity(0.26))
        .overlay(alignment: .bottomLeading) {
            resizeCornerCue(isRight: false)
        }
        .overlay(alignment: .bottomTrailing) {
            resizeCornerCue(isRight: true)
        }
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
            Image(systemName: window.isLockedCopy ? "lock.fill" : window.kind.systemImage)
                .font(.callout.bold())
                .foregroundStyle(Color.cyan)

            Text(window.title)
                .font(.headline)
                .foregroundStyle(Color.white)
                .lineLimit(1)

            if window.isLockedCopy {
                Text("Locked")
                    .font(.caption2.bold())
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.cyan, in: Capsule())
            }

            if window.dockedTo != nil {
                Button(action: onUndock) {
                    Image(systemName: "link")
                        .font(.callout.bold())
                        .foregroundStyle(Color.cyan)
                        .frame(width: 40, height: 40)
                        .background(Color.cyan.opacity(0.20), in: Circle())
                }
                .buttonStyle(.plain)
                .contentShape(Circle())
                .hoverEffect(.highlight)
                .help("Undock window")
            }
        }
    }

    private var tabStrip: some View {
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
                            Text(member.kind.shortTitle)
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

            if !windowManager.pinnedCopies.isEmpty {
                pinnedCountMenu
            }

            if sceneManager.isImmersiveOpen {
                recenterButton
            }

            presetsMenu
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .glassBackgroundEffect(in: Capsule())
    }

    private var statusReadout: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(bridge.isConnected ? Color.green : Color.orange)
                .frame(width: 10, height: 10)

            Text(String(format: "%.0f fps", profiler.fps))
                .font(.subheadline.monospacedDigit().bold())
                .foregroundStyle(Color.white.opacity(0.90))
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

    private var pinnedCountMenu: some View {
        Menu {
            ForEach(windowManager.pinnedCopies) { copy in
                Button(role: .destructive) {
                    windowManager.close(id: copy.id)
                } label: {
                    Label("Close \(copy.title)", systemImage: "xmark.circle")
                }
            }
            Divider()
            Button(role: .destructive) {
                windowManager.clearAllPinnedCopies()
            } label: {
                Label("Close All Locked WAILA Cards", systemImage: "trash")
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.callout.bold())
                Text("\(windowManager.pinnedCopies.count)")
                    .font(.subheadline.monospacedDigit().bold())
            }
            .foregroundStyle(Color.cyan)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .hoverEffect(.highlight)
        .help("Manage locked WAILA cards")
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

    private var presetsMenu: some View {
        Menu {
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
