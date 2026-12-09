import SwiftUI

extension WMGroupColor {
    var swiftUIColor: Color {
        switch self {
        case .cyan: return Color.cyan
        case .mint: return Color.mint
        case .lavender: return Color.purple
        case .amber: return Color.orange
        case .rose: return Color.pink
        }
    }
}

/// Reusable Apple visionOS HIG eye-gaze icon button:
/// - `44×44 pt` visual button paired with `16 pt` sibling spacing (`60 pt` center-to-center gaze separation)
/// - Explicit `.contentShape(.hoverEffect, Circle())` for crisp hover halo alignment
/// - Mandatory `.help(label)` (gaze tooltip) and `.accessibilityLabel(label)`
struct WMHigIconButton: View {
    let systemImage: String
    let label: String
    var tint: Color = .clear
    var foreground: Color? = nil
    var role: ButtonRole? = nil
    var isDisabled: Bool = false
    var size: CGFloat = 44
    let action: () -> Void

    var body: some View {
        let inner = max(28, size - 12)
        Button(role: role, action: action) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(foreground ?? (role == .destructive ? Color.red : Color.primary))
                .frame(width: inner, height: inner)
                .contentShape(Circle())
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.circle)
        .tint(tint == .clear ? Color.secondary.opacity(0.22) : tint)
        .fixedSize()
        .contentShape(Circle())
        .contentShape(.hoverEffect, Circle())
        .hoverEffect(.highlight)
        .opacity(isDisabled ? 0.35 : 1.0)
        .disabled(isDisabled)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Apple visionOS HIG Liquid Glass chrome for windows spawned by `WMStore`:
/// - Pure `.glassBackgroundEffect` (ZERO dark opaque scrims blocking physical surroundings)
/// - Semantic `.primary` / `.secondary` vibrancy typography (bold titles, medium body)
/// - Concentric geometry (`32 pt` outer corner radius, `16 pt` padding, `16 pt` inner radii)
/// - Calm `64 pt` title bar with `≥60 pt` center-to-center gaze spacing (secondary actions tucked into a crisp `Menu`)
/// - Respects `@Environment(\.accessibilityReduceMotion)`
struct WMWindowChromeView<Content: View, StatusContent: View>: View {
    static var outerCornerRadius: CGFloat { 32 }
    static var contentInset: CGFloat { 16 }
    static var innerCornerRadius: CGFloat { outerCornerRadius - contentInset } // 16 pt concentric

    let window: WMWindow
    var lockGroup: WMLockGroup? = nil
    var isDockMaster: Bool = false
    var dockedChildCount: Int = 0
    var dockMasterTitle: String? = nil
    let isResizing: Bool
    let snapHighlightEdge: WMDockEdge?
    let onFocus: () -> Void
    let onRename: (String) -> Void
    let onDuplicate: () -> Void
    let onToggleLive: (() -> Void)?
    let onTogglePositionLocked: () -> Void
    let onMatchNeighborHeight: () -> Void
    let onAdjustDockSlide: (Float) -> Void
    let onUndock: () -> Void
    let onCyclePresentation: () -> Void
    var onCollapseToStatusBar: (() -> Void)? = nil
    var onRestoreFromStatusBar: (() -> Void)? = nil
    let onMinimize: () -> Void
    let onClose: () -> Void
    @ViewBuilder let statusContent: () -> StatusContent
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isEditingName: Bool = false
    @State private var draftName: String = ""
    @FocusState private var nameFieldFocused: Bool

    var body: some View {
        if window.presentation == .statusBar {
            statusBarCapsule
        } else {
            fullCard
        }
    }

    private var statusBarCapsule: some View {
        HStack(spacing: 12) {
            statusContent()
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .clipped()

            HStack(spacing: 12) {
                WMHigIconButton(
                    systemImage: "arrow.up.left.and.arrow.down.right",
                    label: "Restore from Status Bar",
                    tint: Color.accentColor.opacity(0.16),
                    foreground: Color.accentColor,
                    action: { (onRestoreFromStatusBar ?? onCyclePresentation)() }
                )

                WMHigIconButton(
                    systemImage: "xmark",
                    label: window.isPopOutInstance ? "Delete \(window.displayTitle)" : "Close \(window.displayTitle)",
                    tint: Color.red.opacity(0.18),
                    role: .destructive,
                    action: onClose
                )
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(2)
        }
        .padding(.horizontal, 16)
        .frame(width: window.displayBaseWidthPt, height: WMWindow.statusBarHeightPt, alignment: .leading)
        .glassBackgroundEffect(in: Capsule())
        .simultaneousGesture(TapGesture().onEnded { onFocus() })
    }

    private var fullCard: some View {
        let shape = RoundedRectangle(cornerRadius: Self.outerCornerRadius, style: .continuous)
        let showMaster = isDockMaster && dockedChildCount > 0
        let accentOutline: Color? = window.payload.validationError != nil
            ? Color.red.opacity(0.75)
            : (lockGroup?.color.swiftUIColor.opacity(0.70)
               ?? (showMaster
                   ? Color.yellow.opacity(0.72)
                   : (window.dock != nil ? Color.accentColor.opacity(0.50) : nil)))

        return VStack(spacing: 0) {
            titleBar
            Divider()
            content()
                .frame(width: window.baseSize.width, height: window.baseSize.height, alignment: .topLeading)
                .clipped()
        }
        .frame(width: window.baseSize.width, height: window.totalBaseHeightPt, alignment: .topLeading)
        .overlay {
            if let edge = snapHighlightEdge {
                snapEdgeGlow(edge: edge)
                    .allowsHitTesting(false)
            }
        }
        .clipShape(shape)
        .overlay {
            if let accentOutline {
                shape.strokeBorder(accentOutline, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .glassBackgroundEffect(in: shape)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isEditingName)
    }

    /// Calm, spacious `64 pt` title bar maintaining `≥60 pt` center-to-center spacing (`44 pt` targets + `16 pt` gaps)
    /// while guaranteeing the right-hand action cluster (`...`, `-`, `X`) is NEVER pushed off or clipped at any width.
    private var titleBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: window.payload.isLockedWaila ? "lock.fill" : window.kind.systemImage)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(window.payload.validationError != nil ? Color.red : Color.accentColor)
                    .fixedSize()
                    .accessibilityHidden(true)

                if isEditingName {
                    TextField("Window Name", text: $draftName)
                        .textFieldStyle(.roundedBorder)
                        .font(.body.weight(.medium))
                        .frame(minWidth: 80, maxWidth: .infinity)
                        .focused($nameFieldFocused)
                        .onAppear {
                            Task { @MainActor in nameFieldFocused = true }
                        }
                        .onSubmit {
                            onRename(draftName)
                            isEditingName = false
                        }
                } else {
                    HStack(spacing: 8) {
                        Text(window.displayTitle)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .minimumScaleFactor(0.84)
                            .layoutPriority(1)

                        if isDockMaster && dockedChildCount > 0 {
                            Label(
                                "Master · +\(dockedChildCount)",
                                systemImage: "crown.fill"
                            )
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.yellow)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.yellow.opacity(0.18), in: Capsule())
                            .help("Master window — dragging moves \(dockedChildCount) docked window\(dockedChildCount == 1 ? "" : "s") together")
                            .accessibilityLabel("Master window with \(dockedChildCount) docked \(dockedChildCount == 1 ? "window" : "windows")")
                        }

                        if window.isPositionLocked {
                            Label("Pinned", systemImage: "pin.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.orange)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(.thinMaterial, in: Capsule())
                        } else if isResizing {
                            Label("Resizing", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(Color.accentColor)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(.thinMaterial, in: Capsule())
                        } else if let grp = lockGroup {
                            Text(grp.name)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(grp.color.swiftUIColor)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(.thinMaterial, in: Capsule())
                        } else if window.payload.isLockedWaila {
                            let isLive = window.payload.isLiveAutoUpdateEnabled
                            Text(isLive ? "Live" : "Frozen")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isLive ? Color.green : Color.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(.thinMaterial, in: Capsule())
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .clipped()
                    .contentShape(Rectangle())
                    .onTapGesture { onFocus() }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if isEditingName {
                HStack(spacing: 12) {
                    WMHigIconButton(
                        systemImage: "checkmark",
                        label: "Save Window Name",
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
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)
            } else {
                // Spacious action cluster: `48 pt` native bordered visionOS targets with `14 pt` gaps = `62 pt` gaze centers, locked at `.layoutPriority(2)`!
                HStack(spacing: 14) {
                    moreActionsMenu

                    WMHigIconButton(
                        systemImage: "minus",
                        label: "Minimize \(window.displayTitle)",
                        tint: Color.secondary.opacity(0.22),
                        size: 48,
                        action: onMinimize
                    )

                    WMHigIconButton(
                        systemImage: "xmark",
                        label: window.isPopOutInstance ? "Delete \(window.displayTitle)" : "Close \(window.displayTitle)",
                        tint: Color.red.opacity(0.32),
                        role: .destructive,
                        size: 48,
                        action: onClose
                    )
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)
            }
        }
        .padding(.horizontal, 16)
        .frame(width: window.baseSize.width, height: WMWindow.titleBarHeightPt)
    }

    /// Groups secondary spatial actions (`Rename`, `Duplicate`, `Pin Mode`, `Live/Frozen`, `Dock Slide Adjust`, `Undock`)
    /// into a single spacious `44 pt` Menu target so the title bar never suffers eye-gaze crowding.
    private var moreActionsMenu: some View {
        Menu {
            Button {
                draftName = window.customName ?? window.title
                isEditingName = true
            } label: {
                Label("Rename Window", systemImage: "pencil")
            }

            if window.kind != .tabletop {
                Button(action: onDuplicate) {
                    Label("Duplicate Window", systemImage: "plus.square.on.square")
                }
            }

            if window.presentation == .floating {
                Button(action: { (onCollapseToStatusBar ?? onCyclePresentation)() }) {
                    Label("Collapse to Status Bar", systemImage: "rectangle.compress.vertical")
                }
            } else {
                Button(action: { (onRestoreFromStatusBar ?? onCyclePresentation)() }) {
                    Label("Float in Workspace", systemImage: "macwindow")
                }
            }

            Button(action: onTogglePositionLocked) {
                Label(
                    window.isPositionLocked ? "Unpin Position & Size" : "Pin Position & Freeze Size",
                    systemImage: window.isPositionLocked ? "lock.open" : "lock.fill"
                )
            }

            if window.payload.isLockedWaila, let onToggleLive {
                Button(action: onToggleLive) {
                    Label(
                        window.payload.isLiveAutoUpdateEnabled ? "Freeze Live Updates" : "Enable Live Auto-Updates",
                        systemImage: window.payload.isLiveAutoUpdateEnabled ? "snowflake" : "dot.radiowaves.left.and.right"
                    )
                }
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
                Button {
                    onAdjustDockSlide(-0.04)
                } label: {
                    Label(
                        dock.edge.isHorizontalNeighbor ? "Nudge Down Along Seam" : "Nudge Left Along Seam",
                        systemImage: dock.edge.isHorizontalNeighbor ? "arrow.down" : "arrow.left"
                    )
                }
                .disabled(window.isPositionLocked)
                Button {
                    onAdjustDockSlide(0.04)
                } label: {
                    Label(
                        dock.edge.isHorizontalNeighbor ? "Nudge Up Along Seam" : "Nudge Right Along Seam",
                        systemImage: dock.edge.isHorizontalNeighbor ? "arrow.up" : "arrow.right"
                    )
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
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.circle)
        .tint(Color.secondary.opacity(0.22))
        .fixedSize()
        .contentShape(Circle())
        .contentShape(.hoverEffect, Circle())
        .hoverEffect(.highlight)
        .help("Window Actions (Rename, Duplicate, Pin, Dock)")
        .accessibilityLabel("Window Actions")
    }

    @ViewBuilder
    private func snapEdgeGlow(edge: WMDockEdge) -> some View {
        switch edge {
        case .left: HStack { Rectangle().fill(Color.accentColor).frame(width: 6); Spacer() }
        case .right: HStack { Spacer(); Rectangle().fill(Color.accentColor).frame(width: 6) }
        case .top: VStack { Rectangle().fill(Color.accentColor).frame(height: 6); Spacer() }
        case .bottom: VStack { Spacer(); Rectangle().fill(Color.accentColor).frame(height: 6) }
        }
    }
}
