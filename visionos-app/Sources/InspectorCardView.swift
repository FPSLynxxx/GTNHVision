import SwiftUI

/// VR-ergonomic floating Liquid Glass inspector card (read-only Tap-to-Inspect).
struct InspectorCardView: View {
    let result: InspectResult
    let isImmersive: Bool
    let onFlyHere: () -> Void
    let onDismiss: () -> Void

    private var statusTint: Color {
        switch result.statusColor {
        case "green": return .green
        case "orange": return .orange
        case "red": return .red
        default: return .cyan
        }
    }

    var body: some View {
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
            if let result = sceneManager.inspectedBlock {
                InspectorCardView(
                    result: result,
                    isImmersive: sceneManager.isImmersiveOpen,
                    onFlyHere: {
                        sceneManager.flyImmersiveTo(x: result.x, y: result.y, z: result.z)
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
        }
    }
}
