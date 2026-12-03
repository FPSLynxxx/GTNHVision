import SwiftUI

/// Shared Liquid Glass frame for every window hosted by `SpatialWindowManager`.
/// Dynamically scales ALL interior content proportionally (`baseSize * userScale`),
/// provides Close / Minimize / Undock controls, and visually highlights active snap edges.
struct SpatialWindowChrome<Content: View>: View {
    let window: SpatialWindow
    let isResizing: Bool
    let snapHighlightEdge: DockEdge?
    let onMinimize: () -> Void
    let onClose: () -> Void
    let onUndock: () -> Void
    let onCyclePin: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        let scale = window.userScale

        // Render once at crisp fixed `baseSize` so corner resizing NEVER reallocates the SwiftUI backing texture!
        // Actual 3D proportional scaling is applied at 0.00 ms CPU cost via RealityKit `att.scale` in SpatialWindowRig.
        VStack(spacing: 0) {
            // Sleek custom title bar (grabbing the RealityKit bar directly above moves this window in 3D)
            HStack(spacing: 8) {
                Image(systemName: window.kind.systemImage)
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
                    .help("Undock window")
                }

                Spacer(minLength: 4)

                if isResizing {
                    Text("\(Int(round(scale * 100)))%")
                        .font(.caption2.monospacedDigit().bold())
                        .foregroundStyle(Color.cyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.45), in: Capsule())
                }

                // Pin Mode cycle button: Free <-> Status Bar HUD <-> 3D World Object
                Button(action: onCyclePin) {
                    HStack(spacing: 4) {
                        Image(systemName: window.pinMode.systemImage)
                            .font(.caption2.bold())
                        if window.pinMode != .floating {
                            Text(window.pinMode.label)
                                .font(.caption2.bold())
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                    .foregroundStyle(window.pinMode == .floating ? Color.white.opacity(0.85) : Color.black)
                    .padding(.horizontal, window.pinMode == .floating ? 7 : 8)
                    .frame(minWidth: 28, minHeight: 28)
                    .background(
                        window.pinMode == .floating ? Color.white.opacity(0.12) : Color.cyan,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .help("Pin to Status Bar HUD or 3D World Object")

                // Minimize button -> collapses to Spatial Dock pill
                Button(action: onMinimize) {
                    Image(systemName: "minus")
                        .font(.caption.bold())
                        .foregroundStyle(Color.white)
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)

                // Close button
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
            .padding(.horizontal, 12)
            .frame(width: window.baseSize.width, height: SpatialWindow.titleBarHeightPt)
            .background(Color.white.opacity(0.06))

            Divider()
                .overlay(Color.white.opacity(0.14))

            // Interior window body (scales dynamically on GPU via RealityKit `att.scale`)
            content()
                .frame(width: window.baseSize.width, height: window.baseSize.height, alignment: .topLeading)
                .clipped()
        }
        .frame(width: window.baseSize.width, height: window.totalBaseHeightPt, alignment: .topLeading)
        .background(Color(red: 0.08, green: 0.10, blue: 0.16).opacity(0.72))
        .overlay(alignment: .bottomTrailing) {
            // Visual corner cue aligned with the 3D RealityKit `SpatialWinResize` handle
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(isResizing ? Color.cyan : Color.white.opacity(0.55))
                .padding(7)
                .background(Color.black.opacity(0.32), in: Circle())
                .padding(6)
        }
        .overlay {
            if let edge = snapHighlightEdge {
                snapEdgeBorder(edge: edge)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(
                    window.dockedTo != nil ? Color.cyan.opacity(0.55) : Color.white.opacity(0.18),
                    lineWidth: window.dockedTo != nil ? 1.5 : 1.0
                )
        )
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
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

/// Floating Spatial Dock pill showing all managed windows (open, minimized, or closed) for 1-pinch restore/toggle.
struct SpatialDockPillView: View {
    @ObservedObject var windowManager: SpatialWindowManager
    @ObservedObject var bridge: BridgeClient
    @ObservedObject var profiler: PerfProfiler
    @ObservedObject var sceneManager: SceneManager

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(bridge.isConnected ? Color.green : Color.orange)
                .frame(width: 8, height: 8)

            Text(String(format: "%.0f fps", profiler.fps))
                .font(.caption.monospacedDigit().bold())
                .foregroundStyle(Color.white.opacity(0.85))

            Divider()
                .frame(height: 18)
                .overlay(Color.white.opacity(0.22))

            ForEach(SpatialWindowKind.allCases) { kind in
                let win = windowManager.window(kind: kind)
                let isVisible = win?.isVisibleInSpace ?? false
                let isMin = (win?.isOpen ?? false) && (win?.isMinimized ?? false)
                let alertCount = (kind == .alerts) ? sceneManager.alertBeacons.count : 0

                Button {
                    windowManager.toggle(kind)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: kind.systemImage)
                            .font(.caption2.bold())
                        Text(shortLabel(for: kind))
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

            Button {
                windowManager.resetLayout()
            } label: {
                Image(systemName: "rectangle.3.group")
                    .font(.caption.bold())
                    .foregroundStyle(Color.white.opacity(0.9))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.bordered)
            .hoverEffect(.highlight)
            .help("Reset window layout")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassBackgroundEffect(in: Capsule())
    }

    private func shortLabel(for kind: SpatialWindowKind) -> String {
        switch kind {
        case .controls: return "Controls"
        case .inspector: return "WAILA"
        case .alerts: return "Alerts"
        }
    }
}
