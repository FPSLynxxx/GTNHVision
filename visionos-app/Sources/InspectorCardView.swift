import SwiftUI

/// VR-ergonomic floating Liquid Glass inspector card + live interactive GTNH GUI streamer.
struct InspectorCardView: View {
    let result: InspectResult?
    let liveGuiImage: UIImage?
    let isLiveGuiOpen: Bool
    let isImmersive: Bool
    let onOpenGui: () -> Void
    let onCloseGui: () -> Void
    let onGuiClick: (Double, Double, Int) -> Void
    let onFlyHere: () -> Void
    let onDismiss: () -> Void

    @State private var useRightClick: Bool = false

    private var statusTint: Color {
        switch result?.statusColor {
        case "green": return .green
        case "orange": return .orange
        case "red": return .red
        default: return .cyan
        }
    }

    var body: some View {
        if isLiveGuiOpen, let uiImage = liveGuiImage {
            liveGuiBody(uiImage)
        } else if let result = result {
            inspectorBody(result)
        }
    }

    private func liveGuiBody(_ uiImage: UIImage) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 9, height: 9)
                Text(result?.name ?? "Live GTNH GUI")
                    .font(.headline)
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                Spacer()
                Button {
                    useRightClick.toggle()
                } label: {
                    Text(useRightClick ? "Right Click" : "Left Click")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 30)
                }
                .buttonStyle(.borderedProminent)
                .tint(useRightClick ? Color.orange : Color.blue)
                .hoverEffect(.highlight)

                Button(action: onCloseGui) {
                    Image(systemName: "xmark")
                        .font(.caption.bold())
                        .foregroundStyle(Color.white)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.bordered)
                .clipShape(Circle())
                .hoverEffect(.highlight)
            }

            // Interactive live Minecraft GUI viewport — gaze + pinch any slot/button to click it in GTNH!
            GeometryReader { geo in
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                    .gesture(
                        SpatialTapGesture()
                            .onEnded { val in
                                let nx = max(0.0, min(1.0, val.location.x / max(1.0, geo.size.width)))
                                let ny = max(0.0, min(1.0, val.location.y / max(1.0, geo.size.height)))
                                onGuiClick(nx, ny, useRightClick ? 1 : 0)
                            }
                    )
            }
            .aspectRatio(uiImage.size.width / max(1.0, uiImage.size.height), contentMode: .fit)
            .frame(width: 720)
        }
        .padding(20)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 26))
    }

    private func inspectorBody(_ result: InspectResult) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header: Status dot + Name + Mod + Dismiss button
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(statusTint)
                    .frame(width: 10, height: 10)
                    .padding(.top, 5)
                VStack(alignment: .leading, spacing: 2) {
                    Text(result.name)
                        .font(.headline)
                        .foregroundStyle(Color.white)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        Text(result.status)
                            .font(.caption2.bold())
                            .foregroundStyle(statusTint)
                        Text("·")
                            .foregroundStyle(Color.secondary)
                        Text(result.mod)
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                }
                Spacer(minLength: 8)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.bold())
                        .foregroundStyle(Color.white)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.bordered)
                .clipShape(Circle())
                .hoverEffect(.highlight)
            }

            if result.progress >= 0 {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: Double(result.progress))
                        .tint(statusTint)
                    if !result.progressText.isEmpty {
                        Text(result.progressText)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                    }
                }
            }

            if !result.euText.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.fill")
                        .font(.caption2)
                        .foregroundStyle(Color.yellow)
                    Text(result.euText)
                        .font(.caption.monospacedDigit().bold())
                        .foregroundStyle(Color.white)
                }
            }

            if !result.lines.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(result.lines.prefix(4), id: \.self) { line in
                        Text(line)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.88))
                            .lineLimit(1)
                    }
                }
            }

            if !result.items.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(result.items.prefix(4), id: \.self) { item in
                        Text("• \(item)")
                            .font(.caption2)
                            .foregroundStyle(Color.white.opacity(0.92))
                            .lineLimit(1)
                    }
                }
            }

            // Open Real GTNH GUI (claim-only, unlimited distance via server-side RemoteGuiNetwork)
            if result.inReach == true {
                Button(action: onOpenGui) {
                    HStack(spacing: 6) {
                        Image(systemName: "macwindow")
                        Text("Open Real GUI")
                            .font(.caption.bold())
                    }
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity, minHeight: 38)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.green)
                .hoverEffect(.highlight)
            } else {
                Text("Outside your claim (read-only)")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }

            if isImmersive {
                Button(action: onFlyHere) {
                    HStack(spacing: 6) {
                        Image(systemName: "scope")
                        Text("Fly Here (1:1)")
                            .font(.caption.bold())
                    }
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.cyan)
                .hoverEffect(.highlight)
            }
        }
        .padding(20)
        .frame(width: 360)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 26))
    }
}

/// Dedicated SwiftUI window that opens directly in front of the user's gaze at comfortable VR reading size.
struct InspectorWindowView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            if sceneManager.inspectedBlock != nil || sceneManager.isLiveGuiOpen {
                InspectorCardView(
                    result: sceneManager.inspectedBlock,
                    liveGuiImage: sceneManager.liveGuiImage,
                    isLiveGuiOpen: sceneManager.isLiveGuiOpen,
                    isImmersive: sceneManager.isImmersiveOpen,
                    onOpenGui: {
                        if let r = sceneManager.inspectedBlock {
                            bridge.sendGuiOpen(x: r.x, y: r.y, z: r.z)
                        }
                    },
                    onCloseGui: {
                        bridge.sendGuiClose()
                    },
                    onGuiClick: { nx, ny, btn in
                        bridge.sendGuiClick(nx: nx, ny: ny, button: btn)
                    },
                    onFlyHere: {
                        if let r = sceneManager.inspectedBlock {
                            sceneManager.flyImmersiveTo(x: r.x, y: r.y, z: r.z)
                        }
                    },
                    onDismiss: {
                        sceneManager.setInspectedBlock(nil)
                        dismissWindow(id: "InspectorWindow")
                    }
                )
            } else {
                VStack(spacing: 10) {
                    Text("Inspecting block…")
                        .font(.headline)
                        .foregroundStyle(Color.white)
                    Button("Close") {
                        dismissWindow(id: "InspectorWindow")
                    }
                    .buttonStyle(.bordered)
                }
                .padding(24)
                .frame(width: 280)
                .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 24))
            }
        }
        .onAppear {
            sceneManager.isInspectorWindowOpen = true
        }
        .onDisappear {
            sceneManager.isInspectorWindowOpen = false
            if sceneManager.isLiveGuiOpen {
                bridge.sendGuiClose()
            }
        }
    }
}
