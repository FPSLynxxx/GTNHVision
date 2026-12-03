import Foundation
import CoreGraphics
import simd

/// Extensible registry of all managed spatial GUI/HUD/UI panels.
/// Adding any future UI panel only requires adding a case here and providing its SwiftUI view.
enum SpatialWindowKind: String, CaseIterable, Identifiable, Hashable, Codable {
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

    var shortTitle: String {
        switch self {
        case .controls: return "Controls"
        case .inspector: return "WAILA"
        case .alerts: return "Alerts"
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

    /// Compact single-row HUD strip width (points) when pinned to `.statusBar`.
    var compactHudWidthPt: CGFloat {
        switch self {
        case .controls: return 430
        case .inspector: return 340
        case .alerts: return 270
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
enum DockEdge: String, Equatable, Codable {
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

/// Which bottom corner is actively being dragged to resize a window.
enum ResizeCorner: Equatable {
    case bottomRight
    case bottomLeft
}

/// Persistent edge-to-edge dock relationship (`self` is docked onto `targetId`'s `edge`).
struct DockLink: Equatable, Codable {
    let targetId: String
    let edge: DockEdge
    /// Cross-axis alignment offset in meters (Y offset for left/right docks, X offset for top/bottom docks).
    var alignOffset: Float
}

/// Whether a live magnetic snap preview represents edge-to-edge docking or center-drop tab merging.
enum SnapKind: Equatable {
    case edge(DockEdge)
    case tabMerge
}

/// Live magnetic snap preview shown while dragging a window close to another window's edge or center.
struct SnapCandidate: Equatable {
    let sourceId: String
    let targetId: String
    let kind: SnapKind
    let alignOffset: Float
    let snappedPosition: SIMD3<Float>
    /// Center of the glowing cyan 3D snap seam bar in workspace-local meters.
    let highlightCenter: SIMD3<Float>
    /// Size `(width, height, depth)` of the glowing cyan 3D snap seam bar in meters.
    let highlightSize: SIMD3<Float>

    var edge: DockEdge? {
        if case .edge(let e) = kind { return e }
        return nil
    }
}

/// Which viewing space is currently hosting the window manager so each mode preserves its own layout.
enum SpatialViewMode: String, Hashable, Codable {
    case tabletop
    case immersive
}

/// One-tap workspace layout presets tailored for GTNH factory viewing.
enum SpatialLayoutPreset: String, CaseIterable, Identifiable {
    case defaultLayout = "default"
    case factoryMonitor = "factory"
    case minimalHUD = "minimal"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .defaultLayout: return "Default"
        case .factoryMonitor: return "Factory Monitor"
        case .minimalHUD: return "Minimal HUD"
        }
    }

    var systemImage: String {
        switch self {
        case .defaultLayout: return "rectangle.split.2x1"
        case .factoryMonitor: return "rectangle.3.group"
        case .minimalHUD: return "menubar.rectangle"
        }
    }
}

/// Saved per-mode placement snapshot so switching between Tabletop and 1:1 (and relaunching) preserves layouts.
struct SpatialWindowPlacement: Equatable, Codable {
    var posX: Float
    var posY: Float
    var posZ: Float
    var userScale: Double
    var dockedTo: DockLink?
    var pinMode: SpatialPinMode
    var isOpen: Bool
    var isMinimized: Bool
    var tabParentId: String?

    var position: SIMD3<Float> {
        SIMD3<Float>(posX, posY, posZ)
    }

    init(
        position: SIMD3<Float>,
        userScale: CGFloat,
        dockedTo: DockLink?,
        pinMode: SpatialPinMode,
        isOpen: Bool,
        isMinimized: Bool,
        tabParentId: String?
    ) {
        self.posX = position.x
        self.posY = position.y
        self.posZ = position.z
        self.userScale = Double(userScale)
        self.dockedTo = dockedTo
        self.pinMode = pinMode
        self.isOpen = isOpen
        self.isMinimized = isMinimized
        self.tabParentId = tabParentId
    }
}

/// How a spatial window is anchored in 3D space.
enum SpatialPinMode: Equatable, Codable {
    /// Free-floating in the 3D workspace (can be grabbed, resized, tabbed, and snapped/docked edge-to-edge).
    case floating
    /// Pinned to the persistent compact HUD Status Bar (head-tracked in 1:1 ImmersiveSpace, top rim in Tabletop).
    case statusBar
    /// Pinned directly to a 3D Minecraft block / machine coordinate `(x, y, z)` in world space (billboarded + tethered).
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

    private enum CodingKeys: String, CodingKey {
        case type, x, y, z
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "statusBar":
            self = .statusBar
        case "worldObject":
            let x = try c.decode(Int.self, forKey: .x)
            let y = try c.decode(Int.self, forKey: .y)
            let z = try c.decode(Int.self, forKey: .z)
            self = .worldObject(x: x, y: y, z: z)
        default:
            self = .floating
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .floating:
            try c.encode("floating", forKey: .type)
        case .statusBar:
            try c.encode("statusBar", forKey: .type)
        case .worldObject(let x, let y, let z):
            try c.encode("worldObject", forKey: .type)
            try c.encode(x, forKey: .x)
            try c.encode(y, forKey: .y)
            try c.encode(z, forKey: .z)
        }
    }
}

/// Full runtime state of a single managed spatial window.
struct SpatialWindow: Identifiable, Equatable {
    /// Approximate RealityKit SwiftUI attachment conversion (~1360 pt per physical meter on visionOS).
    static let pointsPerMeter: Float = 1360.0
    /// Chrome header height in design points (scales proportionally with `userScale`).
    static let titleBarHeightPt: CGFloat = 44.0
    /// Compact 1-row HUD strip height in design points when pinned to `.statusBar`.
    static let compactHudHeightPt: CGFloat = 48.0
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
    var tabParentId: String? = nil
    var activeTabId: String? = nil
    /// Non-nil for multi-instance 3D pinned machine monitor cards (independent of the main WAILA inspector).
    var pinnedInspectSnapshot: InspectResult? = nil
    var zOrder: Int

    var isPinnedCopy: Bool {
        pinnedInspectSnapshot != nil
    }

    var totalBaseHeightPt: CGFloat {
        if pinMode == .statusBar {
            return Self.compactHudHeightPt
        }
        return baseSize.height + Self.titleBarHeightPt
    }

    var displayBaseWidthPt: CGFloat {
        if pinMode == .statusBar {
            return kind.compactHudWidthPt
        }
        return baseSize.width
    }

    var scaledWidthPt: CGFloat {
        displayBaseWidthPt * (pinMode == .statusBar ? 1.0 : userScale)
    }

    var scaledHeightPt: CGFloat {
        totalBaseHeightPt * (pinMode == .statusBar ? 1.0 : userScale)
    }

    var widthMeters: Float {
        Float(scaledWidthPt) / Self.pointsPerMeter
    }

    var heightMeters: Float {
        Float(scaledHeightPt) / Self.pointsPerMeter
    }

    var halfWidthMeters: Float { widthMeters * 0.5 }
    var halfHeightMeters: Float { heightMeters * 0.5 }

    /// Only top-level open, non-minimized windows (not merged as child tabs inside another window) spawn 3D entities.
    var isVisibleInSpace: Bool {
        isOpen && !isMinimized && tabParentId == nil
    }
}
