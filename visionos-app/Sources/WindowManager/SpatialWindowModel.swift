import Foundation
import CoreGraphics
import simd

/// Extensible registry of all managed spatial GUI/HUD/UI panels.
/// Sized to Apple visionOS HIG ergonomics (generous 44–60pt gaze-pinch targets & comfortable spacing).
enum SpatialWindowKind: String, CaseIterable, Identifiable, Hashable, Codable {
    case controls = "controls"
    case inspector = "inspector"
    case alerts = "alerts"
    case dashboards = "dashboards"
    case environment = "environment"

    var id: String { rawValue }

    var defaultTitle: String {
        switch self {
        case .controls: return "GTNH Controls"
        case .inspector: return "WAILA Inspector"
        case .alerts: return "Machine Alerts"
        case .dashboards: return "Custom GUIs"
        case .environment: return "Environment"
        }
    }

    var shortTitle: String {
        switch self {
        case .controls: return "Controls"
        case .inspector: return "WAILA"
        case .alerts: return "Alerts"
        case .dashboards: return "GUIs"
        case .environment: return "Env"
        }
    }

    var systemImage: String {
        switch self {
        case .controls: return "slider.horizontal.3"
        case .inspector: return "cube.transparent"
        case .alerts: return "exclamationmark.triangle.fill"
        case .dashboards: return "rectangle.3.group.fill"
        case .environment: return "cloud.sun.fill"
        }
    }

    /// Design-space point dimensions (at scale 1.0) honoring Apple visionOS HIG target sizes & spacing
    /// with generous breathing room so titles and action buttons NEVER clip or truncate.
    var baseSize: CGSize {
        switch self {
        case .controls: return CGSize(width: 404, height: 676)
        case .inspector: return CGSize(width: 492, height: 334)
        case .alerts: return CGSize(width: 392, height: 344)
        case .dashboards: return CGSize(width: 468, height: 520)
        case .environment: return CGSize(width: 428, height: 560)
        }
    }

    /// Compact single-row HUD strip width (points) when pinned to `.statusBar`.
    var compactHudWidthPt: CGFloat {
        switch self {
        case .controls: return 480
        case .inspector: return 380
        case .alerts: return 310
        case .dashboards: return 400
        case .environment: return 430
        }
    }

    /// Default ergonomic wing spawn position in workspace-local meters for the given viewing space.
    func defaultPosition(for mode: SpatialViewMode) -> SIMD3<Float> {
        switch mode {
        case .tabletop:
            switch self {
            case .controls: return SIMD3<Float>(-0.62, 0.04, 0.0)
            case .inspector: return SIMD3<Float>(0.60, 0.10, 0.0)
            case .alerts: return SIMD3<Float>(0.60, -0.24, 0.0)
            case .dashboards: return SIMD3<Float>(0.0, 0.12, 0.02)
            case .environment: return SIMD3<Float>(-0.18, 0.14, 0.02)
            }
        case .immersive:
            switch self {
            case .controls: return SIMD3<Float>(-0.56, 0.02, 0.0)
            case .inspector: return SIMD3<Float>(0.54, 0.10, 0.0)
            case .alerts: return SIMD3<Float>(0.54, -0.24, 0.0)
            case .dashboards: return SIMD3<Float>(0.0, 0.10, 0.0)
            case .environment: return SIMD3<Float>(-0.16, 0.14, 0.0)
            }
        }
    }

    /// Default ergonomic wing spawn position in workspace-local meters (Tabletop fallback).
    var defaultPosition: SIMD3<Float> {
        defaultPosition(for: .tabletop)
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
    let highlightCenter: SIMD3<Float>
    let highlightSize: SIMD3<Float>
    /// Exact destination `(widthMeters, heightMeters)` of the dragged window (including height-matched scale)
    /// for rendering the full curved destination ghost outline!
    let ghostSize: SIMD2<Float>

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
    var customTitle: String? = nil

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
        tabParentId: String?,
        customTitle: String? = nil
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
        self.customTitle = customTitle
    }
}

/// Persisted snapshot of a duplicated & locked WAILA element so it survives app restarts & updates,
/// and automatically re-validates against the live GTNH world on reconnect.
struct PersistedLockedElement: Equatable, Codable {
    let id: String
    var title: String
    var customTitle: String?
    var posX: Float
    var posY: Float
    var posZ: Float
    var userScale: Double
    var pinMode: SpatialPinMode
    var dockedTo: DockLink?
    var snapshot: InspectResult
    /// Whether this pinned WAILA card participates in background round-robin live refreshing (default `true`).
    var isLiveRefreshEnabled: Bool? = true

    var position: SIMD3<Float> {
        SIMD3<Float>(posX, posY, posZ)
    }
}

/// Persisted snapshot of a popped-out Custom GUI window so it survives restarts & updates.
struct PersistedPoppedDashboard: Equatable, Codable {
    let id: String
    let dashboardId: String
    var title: String
    var customTitle: String?
    var posX: Float
    var posY: Float
    var posZ: Float
    var userScale: Double
    var pinMode: SpatialPinMode
    var dockedTo: DockLink?
    var isMinimized: Bool
    var tabParentId: String? = nil

    var position: SIMD3<Float> {
        SIMD3<Float>(posX, posY, posZ)
    }
}

extension InspectResult {
    /// Returns a lightweight copy without base64 `wailaImage` bytes so `UserDefaults` / `cfprefsd` stays tiny & fast.
    func strippingWailaImage() -> InspectResult {
        InspectResult(
            x: x, y: y, z: z, meta: meta,
            name: name, mod: mod, category: category,
            status: status, statusColor: statusColor,
            progress: progress, progressText: progressText,
            euText: euText, lines: lines, items: items,
            wailaImage: nil, wailaImageWidth: nil, wailaImageHeight: nil,
            wailaError: wailaError, validateId: validateId, isValid: isValid
        )
    }
}

/// Named user-saved HUD/UI workspace layout (persisted in `UserDefaults` so users can switch
/// between custom layouts such as "Power Ops", "Mining", or "Compact Desk" with 1 tap).
struct SavedSpatialLayout: Identifiable, Equatable, Codable {
    let id: String
    var name: String
    var createdAt: Date
    var globalUIScale: Double
    var placements: [String: SpatialWindowPlacement]
    var lockedElements: [PersistedLockedElement]
    var poppedDashboards: [PersistedPoppedDashboard]
    /// Viewing space this layout was captured in (`nil` for legacy layouts saved before per-mode separation).
    var mode: SpatialViewMode? = nil
    /// Persisted workspace root anchor for this mode (`[x, y, z]` volume-local in Tabletop; `[right, up, forward]` head-relative in 1:1).
    var workspaceOffset: [Float]? = nil
}

/// How a spatial window is anchored in 3D space.
enum SpatialPinMode: Equatable, Codable {
    /// Free-floating in the 3D workspace (can be grabbed, resized, tabbed, and snapped/docked edge-to-edge).
    case floating
    /// Pinned to the persistent compact HUD Status Bar (gentle room-anchored lazy-follow in 1:1, top rim in Tabletop).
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
    /// Apple HIG ergonomic title bar height accommodating 44pt gaze-pinch chrome buttons.
    static let titleBarHeightPt: CGFloat = 56.0
    /// Compact 1-row HUD strip height in design points when pinned to `.statusBar`.
    static let compactHudHeightPt: CGFloat = 58.0
    /// Minimum & maximum dynamic content scale bounds.
    static let minScale: CGFloat = 0.58
    static let maxScale: CGFloat = 2.05

    let id: String
    let kind: SpatialWindowKind
    var title: String
    /// Optional user-assigned custom name (persisted across restarts & updates).
    var customTitle: String? = nil
    var baseSize: CGSize
    var userScale: CGFloat
    var position: SIMD3<Float>
    var isOpen: Bool
    var isMinimized: Bool
    var pinMode: SpatialPinMode
    var dockedTo: DockLink?
    var tabParentId: String? = nil
    var activeTabId: String? = nil
    /// Non-nil for duplicated & locked WAILA instances (independent of the primary live WAILA Inspector).
    var pinnedInspectSnapshot: InspectResult? = nil
    /// Non-nil for popped-out Custom GUI windows bound directly to a specific `CustomDashboardSpec.id`.
    var poppedDashboardId: String? = nil
    /// Non-nil when a persisted locked element failed live validation (e.g. target block was broken/changed).
    var validationError: String? = nil
    /// For locked/pinned WAILA cards: enables background round-robin live tooltip refresh (`true` = Live, `false` = Frozen).
    var isLiveRefreshEnabled: Bool = true
    var zOrder: Int

    var displayTitle: String {
        if let c = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
            return c
        }
        return title
    }

    var isLockedCopy: Bool {
        pinnedInspectSnapshot != nil
    }

    var isPinnedCopy: Bool {
        pinnedInspectSnapshot != nil
    }

    var isPoppedDashboard: Bool {
        poppedDashboardId != nil
    }

    var isDynamicInstance: Bool {
        isLockedCopy || isPoppedDashboard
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
