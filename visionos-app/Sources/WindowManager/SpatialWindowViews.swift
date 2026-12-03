import SwiftUI

/// Routes each `SpatialWindow` to its SwiftUI content wrapped in `SpatialWindowChrome`
/// with live snap-edge feedback, dynamic proportional scaling, and 3-way Pin cycling.
struct SpatialManagedWindowView: View {
    let window: SpatialWindow
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var profiler: PerfProfiler
    @EnvironmentObject private var windowManager: SpatialWindowManager

    private var snapEdgeForThisWindow: DockEdge? {
        guard let snap = windowManager.activeSnapPreview else { return nil }
        if snap.targetId == window.id {
            return snap.edge
        }
        if snap.sourceId == window.id {
            return snap.edge.opposite
        }
        return nil
    }

    private var worldPinBlockTarget: (x: Int, y: Int, z: Int)? {
        if let r = sceneManager.inspectedBlock {
            return (r.x, r.y, r.z)
        }
        if let firstAlert = sceneManager.alertBeacons.first {
            return (firstAlert.x, firstAlert.y, firstAlert.z)
        }
        return nil
    }

    var body: some View {
        SpatialWindowChrome(
            window: window,
            isResizing: windowManager.resizingWindowId == window.id,
            snapHighlightEdge: snapEdgeForThisWindow,
            onMinimize: { windowManager.minimize(id: window.id) },
            onClose: { windowManager.close(id: window.id) },
            onUndock: { windowManager.undock(id: window.id) },
            onCyclePin: { windowManager.cyclePinMode(id: window.id, worldBlock: worldPinBlockTarget) }
        ) {
            switch window.kind {
            case .controls:
                ControlPanelView()
            case .inspector:
                if let result = sceneManager.inspectedBlock {
                    InspectorCardView(
                        result: result,
                        isImmersive: sceneManager.isImmersiveOpen,
                        onFlyHere: {
                            sceneManager.flyImmersiveTo(x: result.x, y: result.y, z: result.z)
                        },
                        onDismiss: {
                            windowManager.close(.inspector)
                        }
                    )
                } else {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Tap any block to inspect its 1:1 WAILA tooltip")
                            .font(.subheadline)
                            .foregroundStyle(Color.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(20)
                }
            case .alerts:
                AlertsWindowView()
            }
        }
    }
}

/// Dedicated dockable GregTech Maintenance & Fault Alerts window (can be snapped/docked onto Controls or WAILA,
/// or pinned directly to the HUD Status Bar!).
struct AlertsWindowView: View {
    @EnvironmentObject private var sceneManager: SceneManager

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: sceneManager.alertBeacons.isEmpty ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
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
                        .font(.caption2.bold())
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 28)
                }
                .buttonStyle(.borderedProminent)
                .tint(sceneManager.showAlertBeacons ? Color.orange : Color.gray.opacity(0.35))
                .hoverEffect(.highlight)
            }

            Divider()
                .overlay(Color.white.opacity(0.14))

            if sceneManager.alertBeacons.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(Color.green.opacity(0.85))
                    Text("No GregTech maintenance or structure faults detected.")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(sceneManager.alertBeacons) { alert in
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(alert.severity == "fault" ? Color.red : Color.orange)
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(alert.label)
                                        .font(.caption.bold())
                                        .foregroundStyle(Color.white)
                                        .lineLimit(1)
                                    Text("\(alert.detail) · \(alert.x), \(alert.y), \(alert.z)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(Color.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                if sceneManager.isImmersiveOpen {
                                    Button("Fly") {
                                        sceneManager.flyImmersiveTo(x: alert.x, y: alert.y, z: alert.z)
                                    }
                                    .font(.caption2.bold())
                                    .buttonStyle(.bordered)
                                    .hoverEffect(.highlight)
                                }
                            }
                            .padding(8)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
