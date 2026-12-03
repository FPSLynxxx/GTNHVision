import Foundation
import CoreGraphics
import simd

/// Extensible registry of all managed spatial GUI/HUD/UI panels.
/// Adding any future UI panel only requires adding a case here and providing its SwiftUI view.
enum SpatialWindowKind: String, CaseIterable, Identifiable, Hashable {
    case controls = "controls"
    case inspector = "inspector"
    case alerts = "alerts"

    var id: String { rawValue }

    var defaultTitle: String {
        switch self {
        case .controls: return "GTNH Controls"
        case .inspector: return "WAILA Inspector"
        case .alerts: return "Machine Alerts"
        }
    }

    var systemImage: String {
        switch self {
        case .controls: return "slider.horizontal.3"
        case .inspector: return "cube.transparent"
        case .alerts: return "exclamationmark.triangle.fill"
        }
    }

    /// Design-space point dimensions (at scale 1.0) used for dynamic proportional content scaling.
    var baseSize: CGSize {
        switch self {
        case .controls: return CGSize(width: 316, height: 590)
        case .inspector: return CGSize(width: 420, height: 290)
        case .alerts: return CGSize(width: 300, height: 280)
        }
    }

    /// Default ergonomic wing spawn position in workspace-local meters (frames the center diorama cleanly).
    var defaultPosition: SIMD3<Float> {
        switch self {
        case .controls: return SIMD3<Float>(-0.50, 0.02, 0.0)
        case .inspector: return SIMD3<Float>(0.46, 0.08, 0.0)
        case .alerts: return SIMD3<Float>(0.46, -0.22, 0.0)
        }
    }
}

/// Which edge of a target window another window is docked against.
enum DockEdge: String, Equatable {
    case left
    case right
    case top
    case bottom

    var opposite: DockEdge {
        switch self {
        case .left: return .right
        case .right: return .left
        case .top: return .bottom
        case .bottom: return .top
        }
    }
}

/// Persistent edge-to-edge dock relationship (`self` is docked onto `targetId`'s `edge`).
struct DockLink: Equatable {
    let targetId: String
    let edge: DockEdge
    /// Cross-axis alignment offset in meters (Y offset for left/right docks, X offset for top/bottom docks).
    var alignOffset: Float
}

/// Live magnetic snap preview shown while dragging a window close to another window's side or top/bottom edge.
struct SnapCandidate: Equatable {
    let sourceId: String
    let targetId: String
    let edge: DockEdge
    let alignOffset: Float
    let snappedPosition: SIMD3<Float>
    /// Center of the glowing cyan 3D snap seam bar in workspace-local meters.
    let highlightCenter: SIMD3<Float>
    /// Size `(width, height, depth)` of the glowing cyan 3D snap seam bar in meters.
    let highlightSize: SIMD3<Float>
}

/// Which viewing space is currently hosting the window manager so each mode preserves its own layout.
enum SpatialViewMode: Hashable {
    case tabletop
    case immersive
}

/// Saved per-mode placement snapshot so switching between Tabletop and 1:1 never scrambles windows.
struct SpatialWindowPlacement: Equatable {
    var position: SIMD3<Float>
    var userScale: CGFloat
    var dockedTo: DockLink?
}

/// How a spatial window is anchored in 3D space.
enum SpatialPinMode: Equatable {
    /// Free-floating in the 3D workspace (can be grabbed, resized, and snapped/docked edge-to-edge).
    case floating
    /// Pinned to the persistent HUD Status Bar (head-tracked in 1:1 ImmersiveSpace, top rim in Tabletop).
    case statusBar
    /// Pinned directly to a 3D Minecraft block / machine coordinate `(x, y, z)` in world space (billboarded).
    case worldObject(x: Int, y: Int, z: Int)

    var label: String {
        switch self {
        case .floating: return "Free"
        case .statusBar: return "HUD"
        case .worldObject: return "3D Pin"
        }
    }

    var systemImage: String {
        switch self {
        case .floating: return "pin"
        case .statusBar: return "rectangle.topthird.inset.filled"
        case .worldObject: return "mappin.and.ellipse"
        }
    }
}

/// Full runtime state of a single managed spatial window.
struct SpatialWindow: Identifiable, Equatable {
    /// Approximate RealityKit SwiftUI attachment conversion (~1360 pt per physical meter on visionOS).
    static let pointsPerMeter: Float = 1360.0
    /// Chrome header height in design points (scales proportionally with `userScale`).
    static let titleBarHeightPt: CGFloat = 42.0
    /// Minimum & maximum dynamic content scale bounds.
    static let minScale: CGFloat = 0.55
    static let maxScale: CGFloat = 2.10

    let id: String
    let kind: SpatialWindowKind
    var title: String
    var baseSize: CGSize
    var userScale: CGFloat
    var position: SIMD3<Float>
    var isOpen: Bool
    var isMinimized: Bool
    var pinMode: SpatialPinMode
    var dockedTo: DockLink?
    var zOrder: Int

    var totalBaseHeightPt: CGFloat {
        baseSize.height + Self.titleBarHeightPt
    }

    var scaledWidthPt: CGFloat {
        baseSize.width * userScale
    }

    var scaledHeightPt: CGFloat {
        totalBaseHeightPt * userScale
    }

    var widthMeters: Float {
        Float(scaledWidthPt) / Self.pointsPerMeter
    }

    var heightMeters: Float {
        Float(scaledHeightPt) / Self.pointsPerMeter
    }

    var halfWidthMeters: Float { widthMeters * 0.5 }
    var halfHeightMeters: Float { heightMeters * 0.5 }

    var isVisibleInSpace: Bool {
        isOpen && !isMinimized
    }
}
