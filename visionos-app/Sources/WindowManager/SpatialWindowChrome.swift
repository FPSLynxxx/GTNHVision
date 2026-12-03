import SwiftUI

/// Shared Liquid Glass frame for every window hosted by `SpatialWindowManager`.
/// Supports:
/// - True compact single-row HUD capsule when pinned to `.statusBar`
/// - Multi-tab Liquid Glass title bar with 1-pinch tab switching & tear-off
/// - Dual bottom-left & bottom-right curved corner resize cues
/// - Live magnetic edge-snap AND center-drop "Drop to Tab" highlights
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
        HStack(spacing: 8) {
            compactContent()
            unpinHudButton
        }
        .padding(.horizontal, 12)
        .frame(width: window.displayBaseWidthPt, height: SpatialWindow.compactHudHeightPt, alignment: .leading)
        .background(Color(red: 0.08, green: 0.11, blue: 0.18).opacity(0.76))
        .clipShape(Capsule())
        .overlay(
            Capsule().strokeBorder(Color.cyan.opacity(0.50), lineWidth: 1.2)
        )
        .glassBackgroundEffect(in: Capsule())
    }

    private var unpinHudButton: some View {
        Button(action: onCyclePin) {
            Image(systemName: "pin.slash.fill")
                .font(.caption2.bold())
                .foregroundStyle(Color.cyan)
                .frame(width: 26, height: 26)
                .background(Color.cyan.opacity(0.16), in: Circle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .help("Unpin from HUD Status Bar")
    }

    private var fullWindowCard: some View {
        let corner = RoundedRectangle(cornerRadius: 22, style: .continuous)
        let strokeColor: Color = isTabMergeTarget
            ? Color.cyan
            : (window.dockedTo != nil ? Color.cyan.opacity(0.55) : Color.white.opacity(0.18))
        let strokeWidth: CGFloat = isTabMergeTarget ? 2.5 : (window.dockedTo != nil ? 1.5 : 1.0)

        return VStack(spacing: 0) {
            titleBar

            Divider()
                .overlay(Color.white.opacity(0.14))

            // Interior window body (scales dynamically on GPU via RealityKit `att.scale`)
            content()
                .frame(width: window.baseSize.width, height: window.baseSize.height, alignment: .topLeading)
                .clipped()
        }
        .frame(width: window.baseSize.width, height: window.totalBaseHeightPt, alignment: .topLeading)
        .background(Color(red: 0.08, green: 0.10, blue: 0.16).opacity(0.74))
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
        HStack(spacing: 6) {
            if tabMembers.count > 1 {
                tabStrip
            } else {
                singleTitleHeader
            }

            Spacer(minLength: 4)

            if isResizing {
                Text("\(Int(round(window.userScale * 100)))%")
                    .font(.caption2.monospacedDigit().bold())
                    .foregroundStyle(Color.cyan)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.45), in: Capsule())
            }

            pinButton
            if !window.isPinnedCopy {
                minimizeButton
            }
            closeButton
        }
        .padding(.horizontal, 12)
        .frame(width: window.baseSize.width, height: SpatialWindow.titleBarHeightPt)
        .background(Color.white.opacity(0.06))
    }

    private var singleTitleHeader: some View {
        HStack(spacing: 6) {
            Image(systemName: window.isPinnedCopy ? "mappin.and.ellipse" : window.kind.systemImage)
                .font(.caption.bold())
                .foregroundStyle(Color.cyan)

            Text(window.title)
                .font(.subheadline.bold())
                .foregroundStyle(Color.white)
                .lineLimit(1)

            if window.dockedTo != nil {
                Button(action: onUndock) {
                    Image(systemName: "link")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.cyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Color.cyan.opacity(0.18), in: Capsule())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .help("Undock window")
            }
        }
    }

    private var tabStrip: some View {
        HStack(spacing: 4) {
            ForEach(tabMembers) { member in
                let isSelected = member.id == activeTabId
                HStack(spacing: 3) {
                    Button {
                        onSelectTab(member.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: member.kind.systemImage)
                                .font(.caption2.bold())
                            Text(member.kind.shortTitle)
                                .font(.caption2.bold())
                                .lineLimit(1)
                        }
                        .foregroundStyle(isSelected ? Color.black : Color.white.opacity(0.85))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)

                    if member.id != window.id {
                        Button {
                            onDetachTab(member.id)
                        } label: {
                            Image(systemName: "arrow.up.forward.square")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(isSelected ? Color.black.opacity(0.75) : Color.cyan)
                                .padding(.trailing, 5)
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                        .help("Pop tab out into floating window")
                    }
                }
                .background(isSelected ? Color.cyan : Color.white.opacity(0.12), in: Capsule())
            }
        }
    }

    private var tabMergeBadge: some View {
        HStack(spacing: 6) {
            Image(systemName: "square.stack.fill")
            Text("Drop to Stack as Tab")
                .font(.caption.bold())
        }
        .foregroundStyle(Color.black)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.cyan, in: Capsule())
        .shadow(color: Color.cyan.opacity(0.45), radius: 8)
    }

    private var pinButton: some View {
        let isFloating = window.pinMode == .floating
        return Button(action: onCyclePin) {
            HStack(spacing: 4) {
                Image(systemName: window.pinMode.systemImage)
                    .font(.caption2.bold())
                if !isFloating {
                    Text(window.pinMode.label)
                        .font(.caption2.bold())
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .foregroundStyle(isFloating ? Color.white.opacity(0.85) : Color.black)
            .padding(.horizontal, isFloating ? 7 : 8)
            .frame(minWidth: 28, minHeight: 28)
            .background(isFloating ? Color.white.opacity(0.12) : Color.cyan, in: Capsule())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .help("Pin to Status Bar HUD or 3D World Object")
    }

    private var minimizeButton: some View {
        Button(action: onMinimize) {
            Image(systemName: "minus")
                .font(.caption.bold())
                .foregroundStyle(Color.white)
                .frame(width: 28, height: 28)
                .background(Color.white.opacity(0.12), in: Circle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.caption.bold())
                .foregroundStyle(Color.white)
                .frame(width: 28, height: 28)
                .background(Color.red.opacity(0.28), in: Circle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    private func resizeCornerCue(isRight: Bool) -> some View {
        CornerArcShape(isRight: isRight)
            .stroke(
                isResizing ? Color.cyan : Color.white.opacity(0.45),
                style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
            )
            .frame(width: 16, height: 16)
            .padding(7)
    }

    @ViewBuilder
    private func snapEdgeBorder(edge: DockEdge) -> some View {
        let glow = Color.cyan
        switch edge {
        case .left:
            HStack { Rectangle().fill(glow).frame(width: 5); Spacer() }
        case .right:
            HStack { Spacer(); Rectangle().fill(glow).frame(width: 5) }
        case .top:
            VStack { Rectangle().fill(glow).frame(height: 5); Spacer() }
        case .bottom:
            VStack { Spacer(); Rectangle().fill(glow).frame(height: 5) }
        }
    }
}

/// Native visionOS-style subtle curved corner resize arc cue.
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

/// Floating Spatial Dock pill showing all managed windows, active 3D pins, Recenter UI, and Layout Presets.
struct SpatialDockPillView: View {
    @ObservedObject var windowManager: SpatialWindowManager
    @ObservedObject var bridge: BridgeClient
    @ObservedObject var profiler: PerfProfiler
    @ObservedObject var sceneManager: SceneManager

    var body: some View {
        HStack(spacing: 10) {
            statusReadout

            Divider()
                .frame(height: 18)
                .overlay(Color.white.opacity(0.22))

            windowToggleButtons

            if !windowManager.pinnedCopies.isEmpty {
                pinnedCountMenu
            }

            if sceneManager.isImmersiveOpen {
                recenterButton
            }

            presetsMenu
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassBackgroundEffect(in: Capsule())
    }

    private var statusReadout: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(bridge.isConnected ? Color.green : Color.orange)
                .frame(width: 8, height: 8)

            Text(String(format: "%.0f fps", profiler.fps))
                .font(.caption.monospacedDigit().bold())
                .foregroundStyle(Color.white.opacity(0.85))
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
                HStack(spacing: 5) {
                    Image(systemName: kind.systemImage)
                        .font(.caption2.bold())
                    Text(kind.shortTitle)
                        .font(.caption.bold())
                        .lineLimit(1)
                        .fixedSize()
                    if alertCount > 0 {
                        Text("\(alertCount)")
                            .font(.caption2.monospacedDigit().bold())
                            .padding(.horizontal, 5)
                            .background(Color.orange, in: Capsule())
                    } else if isMin {
                        Circle()
                            .fill(Color.cyan)
                            .frame(width: 6, height: 6)
                    }
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 10)
                .frame(minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .tint(isVisible ? Color.blue.opacity(0.8) : (isMin ? Color.cyan.opacity(0.35) : Color.gray.opacity(0.3)))
            .hoverEffect(.highlight)
        }
    }

    private var pinnedCountMenu: some View {
        Menu {
            ForEach(windowManager.pinnedCopies) { copy in
                Button(role: .destructive) {
                    windowManager.close(id: copy.id)
                } label: {
                    Label("Remove \(copy.title)", systemImage: "xmark.circle")
                }
            }
            Divider()
            Button(role: .destructive) {
                windowManager.clearAllPinnedCopies()
            } label: {
                Label("Clear All 3D Pins", systemImage: "trash")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "mappin.and.ellipse")
                    .font(.caption2.bold())
                Text("\(windowManager.pinnedCopies.count)")
                    .font(.caption2.monospacedDigit().bold())
            }
            .foregroundStyle(Color.cyan)
            .padding(.horizontal, 8)
            .frame(minHeight: 32)
        }
        .buttonStyle(.bordered)
        .hoverEffect(.highlight)
        .help("Manage 3D pinned machine cards")
    }

    private var recenterButton: some View {
        Button {
            windowManager.onRecenterWorkspace?()
        } label: {
            Image(systemName: "viewfinder")
                .font(.caption.bold())
                .foregroundStyle(Color.cyan)
                .frame(width: 32, height: 32)
        }
        .buttonStyle(.bordered)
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
                .font(.caption.bold())
                .foregroundStyle(Color.white.opacity(0.9))
                .frame(width: 32, height: 32)
        }
        .buttonStyle(.bordered)
        .hoverEffect(.highlight)
        .help("Workspace layout presets")
    }
}
