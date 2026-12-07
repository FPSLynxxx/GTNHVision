import Foundation
import CoreGraphics
import simd

// MARK: - Window Identity & Kind

/// Extensible catalog of spatial windows spawned from the native XROS Control Hub.
/// Note: Main Settings / Controls live in the native XROS `WindowGroup` (`WMControlHubView`),
/// while everything spawned from it lives inside `WMStore` / `WMRig`.
enum WMWindowKind: Hashable, Codable, Identifiable {
    case tabletop
    case waila
    case alerts
    case dashboards
    case environment
    case custom(String)

    static let builtInSpawnables: [WMWindowKind] = [.tabletop, .waila, .alerts, .dashboards, .environment]

    var id: String {
        switch self {
        case .tabletop: return "tabletop"
        case .waila: return "waila"
        case .alerts: return "alerts"
        case .dashboards: return "dashboards"
        case .environment: return "environment"
        case .custom(let slug): return "custom.\(slug)"
        }
    }

    var defaultTitle: String {
        switch self {
        case .tabletop: return "3D Tabletop"
        case .waila: return "WAILA Inspector"
        case .alerts: return "Machine Alerts"
        case .dashboards: return "Custom GUIs"
        case .environment: return "Environment"
        case .custom(let slug): return slug.capitalized
        }
    }

    var shortTitle: String {
        switch self {
        case .tabletop: return "Tabletop"
        case .waila: return "WAILA"
        case .alerts: return "Alerts"
        case .dashboards: return "GUIs"
        case .environment: return "Env"
        case .custom(let slug): return slug.capitalized
        }
    }

    var systemImage: String {
        switch self {
        case .tabletop: return "cube.fill"
        case .waila: return "cube.transparent"
        case .alerts: return "exclamationmark.triangle.fill"
        case .dashboards: return "rectangle.3.group.fill"
        case .environment: return "cloud.sun.fill"
        case .custom: return "macwindow"
        }
    }

    var defaultSizePt: CGSize {
        switch self {
        case .tabletop: return CGSize(width: 580, height: 320)
        case .waila: return CGSize(width: 492, height: 340)
        case .alerts: return CGSize(width: 424, height: 350)
        case .dashboards: return CGSize(width: 468, height: 460)
        case .environment: return CGSize(width: 428, height: 460)
        case .custom: return CGSize(width: 424, height: 380)
        }
    }

    var statusBarWidthPt: CGFloat {
        switch self {
        case .tabletop: return 390
        case .waila: return 380
        case .alerts: return 310
        case .dashboards: return 400
        case .environment: return 420
        case .custom: return 340
        }
    }

    func defaultSpawnPosition(for mode: WMViewMode) -> SIMD3<Float> {
        switch mode {
        case .tabletop:
            switch self {
            case .tabletop: return SIMD3<Float>(0.0, 0.02, 0.0)
            case .waila: return SIMD3<Float>(0.47, 0.22, 0.0)
            case .alerts: return SIMD3<Float>(0.47, -0.22, 0.0)
            case .environment: return SIMD3<Float>(-0.47, 0.22, 0.0)
            case .dashboards: return SIMD3<Float>(-0.47, -0.24, 0.0)
            case .custom: return SIMD3<Float>(-0.47, -0.24, 0.0)
            }
        case .immersive:
            switch self {
            case .tabletop: return SIMD3<Float>(0.0, -0.22, 0.10)
            case .waila: return SIMD3<Float>(0.52, 0.08, 0.0)
            case .alerts: return SIMD3<Float>(0.52, -0.24, 0.0)
            case .dashboards: return SIMD3<Float>(0.0, 0.08, 0.0)
            case .environment: return SIMD3<Float>(-0.52, 0.08, 0.0)
            case .custom: return SIMD3<Float>(0.0, -0.08, 0.02)
            }
        }
    }

    private enum CodingKeys: String, CodingKey { case type, slug }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "tabletop": self = .tabletop
        case "waila": self = .waila
        case "alerts": self = .alerts
        case "dashboards": self = .dashboards
        case "environment": self = .environment
        default:
            self = .custom(try c.decodeIfPresent(String.self, forKey: .slug) ?? "panel")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .tabletop: try c.encode("tabletop", forKey: .type)
        case .waila: try c.encode("waila", forKey: .type)
        case .alerts: try c.encode("alerts", forKey: .type)
        case .dashboards: try c.encode("dashboards", forKey: .type)
        case .environment: try c.encode("environment", forKey: .type)
        case .custom(let slug):
            try c.encode("custom", forKey: .type)
            try c.encode(slug, forKey: .slug)
        }
    }
}

// MARK: - View Mode, Presentation & Geometry Helpers

enum WMViewMode: String, Hashable, Codable, CaseIterable {
    case tabletop
    case immersive
}

enum WMPresentationMode: Equatable, Hashable, Codable {
    /// Free-floating 3D card on the viewer-centered orbital workspace shell (supports orbit drag, independent W×H resize, magnetic snap, master move).
    case floating
    /// Compact 1-row capsule pinned to the lazy-follow workspace Status Bar.
    case statusBar

    var label: String {
        switch self {
        case .floating: return "Float"
        case .statusBar: return "Status"
        }
    }

    var systemImage: String {
        switch self {
        case .floating: return "macwindow"
        case .statusBar: return "menubar.rectangle"
        }
    }

    private enum CodingKeys: String, CodingKey { case type }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "statusBar":
            self = .statusBar
        default:
            // Migrates any retired legacy `"worldPinned"` state cleanly to `.floating`.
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
        }
    }
}

enum WMDockEdge: String, Equatable, Hashable, Codable, CaseIterable {
    case left
    case right
    case top
    case bottom

    var opposite: WMDockEdge {
        switch self {
        case .left: return .right
        case .right: return .left
        case .top: return .bottom
        case .bottom: return .top
        }
    }

    var isHorizontalNeighbor: Bool {
        self == .left || self == .right
    }
}

/// Persistent edge-to-edge magnetic dock link with adjustable cross-axis slide offset.
struct WMDockAttachment: Equatable, Hashable, Codable {
    var parentId: String
    var edge: WMDockEdge
    /// Adjustable offset along the docked seam (Y offset for left/right docks, X arc offset for top/bottom docks).
    var slideOffset: Float
}

enum WMResizeCorner: String, Equatable, Hashable, Codable {
    case bottomRight
    case bottomLeft
}

enum WMArrangeStyle: String, CaseIterable, Identifiable, Codable {
    case curvedArc = "arc"
    case verticalStack = "stack"
    case horizontalRow = "row"
    case grid = "grid"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .curvedArc: return "Tidy Arc"
        case .verticalStack: return "Stack"
        case .horizontalRow: return "Row"
        case .grid: return "Grid"
        }
    }

    var systemImage: String {
        switch self {
        case .curvedArc: return "sparkles"
        case .verticalStack: return "rectangle.stack"
        case .horizontalRow: return "rectangle.split.3x1"
        case .grid: return "square.grid.2x2"
        }
    }
}

enum WMGroupColor: String, CaseIterable, Identifiable, Codable, Hashable {
    case cyan
    case mint
    case lavender
    case amber
    case rose

    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

/// First-class Lock Group metadata enabling quick configuration (rename, color, hide/show, pin-position, ungroup).
struct WMLockGroup: Identifiable, Equatable, Codable {
    let id: String
    var name: String
    var color: WMGroupColor
}

/// Ephemeral soft-delete Undo toast shown for ~4s after confirmed destructive actions.
struct WMToastNotice: Identifiable, Equatable {
    let id: String
    let message: String
    let canUndo: Bool
}
/// Live magnetic snap preview rendered while dragging near another window's edge.
struct WMSnapCandidate: Equatable {
    let sourceId: String
    let targetId: String
    let edge: WMDockEdge
    let slideOffset: Float
    let snappedPosition: SIMD3<Float>
    let seamCenter: SIMD3<Float>
    let seamSize: SIMD3<Float>
    let ghostSize: SIMD2<Float>
    /// True if the overlap-avoidance solver shifted `slideOffset` to prevent colliding with another docked window.
    let adjustedForOverlap: Bool
}

// MARK: - Window Payload (Live, Duplicate & Lock, Pop-Out)

enum WMWindowPayload: Equatable, Codable {
    /// Standard live window tracking the active stream (e.g., primary WAILA, Alerts, Environment).
    case live
    /// Duplicated & locked WAILA snapshot with optional background live auto-updates, disk-cached PNG key, and dimension ID.
    case lockedWaila(
        snapshot: InspectResult,
        isLiveAutoUpdate: Bool,
        validationError: String?,
        cachedImageKey: String?,
        dim: Int32? = nil
    )
    /// Popped-out Custom Dashboard bound to a specific `CustomDashboardSpec.id`.
    case poppedDashboard(dashboardId: String)
    /// General duplicated window copy preserving a link to the template window it was cloned from.
    case duplicated(originId: String)

    private enum CodingKeys: String, CodingKey {
        case live, lockedWaila, poppedDashboard, duplicated
    }

    private enum LockedWailaKeys: String, CodingKey {
        case snapshot, isLiveAutoUpdate, validationError, cachedImageKey, dim
    }

    private enum PoppedDashboardKeys: String, CodingKey {
        case dashboardId
    }

    private enum DuplicatedKeys: String, CodingKey {
        case originId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.lockedWaila) {
            let nested = try c.nestedContainer(keyedBy: LockedWailaKeys.self, forKey: .lockedWaila)
            let snapshot = try nested.decode(InspectResult.self, forKey: .snapshot)
            let isLive = try nested.decodeIfPresent(Bool.self, forKey: .isLiveAutoUpdate) ?? true
            let err = try nested.decodeIfPresent(String.self, forKey: .validationError)
            let key = try nested.decodeIfPresent(String.self, forKey: .cachedImageKey)
            let dim = try nested.decodeIfPresent(Int32.self, forKey: .dim)
            self = .lockedWaila(
                snapshot: snapshot,
                isLiveAutoUpdate: isLive,
                validationError: err,
                cachedImageKey: key,
                dim: dim
            )
        } else if c.contains(.poppedDashboard) {
            let nested = try c.nestedContainer(keyedBy: PoppedDashboardKeys.self, forKey: .poppedDashboard)
            self = .poppedDashboard(dashboardId: try nested.decode(String.self, forKey: .dashboardId))
        } else if c.contains(.duplicated) {
            let nested = try c.nestedContainer(keyedBy: DuplicatedKeys.self, forKey: .duplicated)
            self = .duplicated(originId: try nested.decode(String.self, forKey: .originId))
        } else {
            self = .live
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .live:
            _ = c.nestedContainer(keyedBy: CodingKeys.self, forKey: .live)
        case .lockedWaila(let snapshot, let isLiveAutoUpdate, let validationError, let cachedImageKey, let dim):
            var nested = c.nestedContainer(keyedBy: LockedWailaKeys.self, forKey: .lockedWaila)
            try nested.encode(snapshot, forKey: .snapshot)
            try nested.encode(isLiveAutoUpdate, forKey: .isLiveAutoUpdate)
            try nested.encodeIfPresent(validationError, forKey: .validationError)
            try nested.encodeIfPresent(cachedImageKey, forKey: .cachedImageKey)
            try nested.encodeIfPresent(dim, forKey: .dim)
        case .poppedDashboard(let dashboardId):
            var nested = c.nestedContainer(keyedBy: PoppedDashboardKeys.self, forKey: .poppedDashboard)
            try nested.encode(dashboardId, forKey: .dashboardId)
        case .duplicated(let originId):
            var nested = c.nestedContainer(keyedBy: DuplicatedKeys.self, forKey: .duplicated)
            try nested.encode(originId, forKey: .originId)
        }
    }

    var isLockedWaila: Bool {
        if case .lockedWaila = self { return true }
        return false
    }

    var isPoppedDashboard: Bool {
        if case .poppedDashboard = self { return true }
        return false
    }

    var isLiveAutoUpdateEnabled: Bool {
        if case .lockedWaila(_, let live, _, _, _) = self { return live }
        return true
    }

    var lockedSnapshot: InspectResult? {
        if case .lockedWaila(let snap, _, _, _, _) = self { return snap }
        return nil
    }

    var validationError: String? {
        if case .lockedWaila(_, _, let err, _, _) = self { return err }
        return nil
    }

    var cachedImageKey: String? {
        if case .lockedWaila(_, _, _, let key, _) = self { return key }
        return nil
    }

    var lockedDim: Int32? {
        if case .lockedWaila(_, _, _, _, let dim) = self { return dim }
        return nil
    }

    var dashboardId: String? {
        if case .poppedDashboard(let id) = self { return id }
        return nil
    }

    /// Self-contained inline-image stripper so `SpatialWM` has zero dependency on legacy `WindowManager/`.
    static func stripInlineImage(_ snap: InspectResult) -> InspectResult {
        InspectResult(
            x: snap.x, y: snap.y, z: snap.z, meta: snap.meta,
            name: snap.name, mod: snap.mod, category: snap.category,
            status: snap.status, statusColor: snap.statusColor,
            progress: snap.progress, progressText: snap.progressText,
            euText: snap.euText, lines: snap.lines, items: snap.items,
            wailaImage: nil, wailaImageWidth: nil, wailaImageHeight: nil,
            wailaError: snap.wailaError, validateId: snap.validateId, isValid: snap.isValid
        )
    }

    /// Returns a lightweight copy stripping inline base64 `wailaImage` bytes so session persistence stays tiny.
    func strippingInlineImageData() -> WMWindowPayload {
        switch self {
        case .lockedWaila(let snap, let live, let err, let key, let dim):
            return .lockedWaila(
                snapshot: Self.stripInlineImage(snap),
                isLiveAutoUpdate: live,
                validationError: err,
                cachedImageKey: key,
                dim: dim
            )
        default:
            return self
        }
    }
}

// MARK: - Codable SIMD3 Wrapper

struct WMVEC3: Equatable, Hashable, Codable {
    var x: Float
    var y: Float
    var z: Float

    init(_ v: SIMD3<Float>) {
        self.x = v.x
        self.y = v.y
        self.z = v.z
    }

    init(x: Float, y: Float, z: Float) {
        self.x = x
        self.y = y
        self.z = z
    }

    var simd: SIMD3<Float> { SIMD3<Float>(x, y, z) }
}

// MARK: - Core Spatial Window Model

struct WMWindow: Identifiable, Equatable, Codable {
    static let pointsPerMeter: Float = 1360.0
    /// Apple visionOS HIG title bar height (`64pt`) accommodating `44pt` gaze targets + `10pt` breathing room.
    static let titleBarHeightPt: CGFloat = 64.0
    /// Compact 1-row Status Bar capsule height (`64pt`) for effortless eye-gaze targeting.
    static let statusBarHeightPt: CGFloat = 64.0
    /// Minimum & maximum dynamic content scale & independent W×H resize bounds.
    static let minScale: CGFloat = 0.55
    static let maxScale: CGFloat = 2.20
    static let minBaseWidthPt: CGFloat = 300.0
    static let maxBaseWidthPt: CGFloat = 980.0
    static let minBaseHeightPt: CGFloat = 180.0
    static let maxBaseHeightPt: CGFloat = 820.0

    let id: String
    var kind: WMWindowKind
    var title: String
    var customName: String?
    var baseWidthPt: Double
    var baseHeightPt: Double
    var userScale: Double
    var positionVec: WMVEC3
    var isOpen: Bool
    var isMinimized: Bool
    var presentation: WMPresentationMode
    var dock: WMDockAttachment?
    /// Optional shared lock-group identifier: windows sharing a non-nil `lockGroupId` move together as a rigid cluster.
    var lockGroupId: String?
    /// When true, the window cannot be accidentally dragged, resized, or nudged by overlap repulsion (#7).
    var isPositionLocked: Bool = false
    var payload: WMWindowPayload
    var zOrder: Int
    /// True for unlimited popped-out or duplicated instances (closed instances are pruned rather than kept as singletons).
    var isPopOutInstance: Bool

    var position: SIMD3<Float> {
        get { positionVec.simd }
        set { positionVec = WMVEC3(newValue) }
    }

    var baseSize: CGSize {
        CGSize(width: baseWidthPt, height: baseHeightPt)
    }

    var displayTitle: String {
        if let custom = customName?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        return title
    }

    var displayBaseWidthPt: CGFloat {
        presentation == .statusBar ? kind.statusBarWidthPt : CGFloat(baseWidthPt)
    }

    var totalBaseHeightPt: CGFloat {
        presentation == .statusBar ? Self.statusBarHeightPt : (CGFloat(baseHeightPt) + Self.titleBarHeightPt)
    }

    var isVisibleInSpace: Bool {
        isOpen && !isMinimized
    }

    func widthMeters(globalScale: CGFloat = 1.0, scaleOverride: CGFloat? = nil, sizeOverridePt: CGSize? = nil) -> Float {
        let s: CGFloat = presentation == .statusBar ? 1.0 : ((scaleOverride ?? CGFloat(userScale)) * globalScale)
        let wPt: CGFloat = presentation == .statusBar ? kind.statusBarWidthPt : (sizeOverridePt?.width ?? CGFloat(baseWidthPt))
        return Float(wPt * s) / Self.pointsPerMeter
    }

    func heightMeters(globalScale: CGFloat = 1.0, scaleOverride: CGFloat? = nil, sizeOverridePt: CGSize? = nil) -> Float {
        let s: CGFloat = presentation == .statusBar ? 1.0 : ((scaleOverride ?? CGFloat(userScale)) * globalScale)
        let hPt: CGFloat = presentation == .statusBar
            ? Self.statusBarHeightPt
            : ((sizeOverridePt?.height ?? CGFloat(baseHeightPt)) + Self.titleBarHeightPt)
        return Float(hPt * s) / Self.pointsPerMeter
    }

    func halfSizeMeters(globalScale: CGFloat = 1.0, scaleOverride: CGFloat? = nil, sizeOverridePt: CGSize? = nil) -> SIMD2<Float> {
        SIMD2<Float>(
            widthMeters(globalScale: globalScale, scaleOverride: scaleOverride, sizeOverridePt: sizeOverridePt) * 0.5,
            heightMeters(globalScale: globalScale, scaleOverride: scaleOverride, sizeOverridePt: sizeOverridePt) * 0.5
        )
    }

    func strippingInlineImageData() -> WMWindow {
        var copy = self
        copy.payload = payload.strippingInlineImageData()
        return copy
    }
}

extension WMWindow {
    private enum DecodeKeys: String, CodingKey {
        case id, kind, title, customName, baseWidthPt, baseHeightPt, userScale
        case positionVec, isOpen, isMinimized, presentation, dock, lockGroupId
        case isPositionLocked, payload, zOrder, isPopOutInstance
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DecodeKeys.self)
        let decodedKind = try c.decodeIfPresent(WMWindowKind.self, forKey: .kind) ?? .custom("panel")
        self.id = try c.decode(String.self, forKey: .id)
        self.kind = decodedKind
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? decodedKind.defaultTitle
        self.customName = try c.decodeIfPresent(String.self, forKey: .customName)
        let rawW = try c.decodeIfPresent(Double.self, forKey: .baseWidthPt) ?? Double(decodedKind.defaultSizePt.width)
        let rawH = try c.decodeIfPresent(Double.self, forKey: .baseHeightPt) ?? Double(decodedKind.defaultSizePt.height)
        let rawScale = try c.decodeIfPresent(Double.self, forKey: .userScale) ?? 1.0
        self.baseWidthPt = (rawW.isFinite && rawW > 0) ? rawW : Double(decodedKind.defaultSizePt.width)
        self.baseHeightPt = (rawH.isFinite && rawH > 0) ? rawH : Double(decodedKind.defaultSizePt.height)
        self.userScale = rawScale.isFinite ? min(max(rawScale, Double(Self.minScale)), Double(Self.maxScale)) : 1.0
        self.positionVec = try c.decodeIfPresent(WMVEC3.self, forKey: .positionVec)
            ?? WMVEC3(decodedKind.defaultSpawnPosition(for: .tabletop))
        self.isOpen = try c.decodeIfPresent(Bool.self, forKey: .isOpen) ?? false
        self.isMinimized = try c.decodeIfPresent(Bool.self, forKey: .isMinimized) ?? false
        self.presentation = try c.decodeIfPresent(WMPresentationMode.self, forKey: .presentation) ?? .floating
        self.dock = try c.decodeIfPresent(WMDockAttachment.self, forKey: .dock)
        self.lockGroupId = try c.decodeIfPresent(String.self, forKey: .lockGroupId)
        self.isPositionLocked = try c.decodeIfPresent(Bool.self, forKey: .isPositionLocked) ?? false
        self.payload = try c.decodeIfPresent(WMWindowPayload.self, forKey: .payload) ?? .live
        self.zOrder = try c.decodeIfPresent(Int.self, forKey: .zOrder) ?? 1
        self.isPopOutInstance = try c.decodeIfPresent(Bool.self, forKey: .isPopOutInstance) ?? false
    }
}

// MARK: - Immutable Workspace Snapshot (Undo/Redo, Presets, Session Persistence)

struct WMLayoutSnapshot: Equatable, Codable {
    var windows: [WMWindow]
    var lockGroups: [WMLockGroup] = []
    var globalUIScale: Double
    var areAllHidden: Bool
    var syncDockedResize: Bool = false
    var workspaceAnchor: WMVEC3

    func strippingInlineImageData() -> WMLayoutSnapshot {
        WMLayoutSnapshot(
            windows: windows.map { $0.strippingInlineImageData() },
            lockGroups: lockGroups,
            globalUIScale: globalUIScale,
            areAllHidden: areAllHidden,
            syncDockedResize: syncDockedResize,
            workspaceAnchor: workspaceAnchor
        )
    }
}

extension WMLayoutSnapshot {
    private enum DecodeKeys: String, CodingKey {
        case windows, lockGroups, globalUIScale, areAllHidden, syncDockedResize, workspaceAnchor
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DecodeKeys.self)
        self.windows = try c.decodeIfPresent([WMWindow].self, forKey: .windows) ?? []
        self.lockGroups = try c.decodeIfPresent([WMLockGroup].self, forKey: .lockGroups) ?? []
        let rawScale = try c.decodeIfPresent(Double.self, forKey: .globalUIScale) ?? 1.0
        self.globalUIScale = rawScale.isFinite ? min(max(rawScale, 0.70), 1.75) : 1.0
        self.areAllHidden = try c.decodeIfPresent(Bool.self, forKey: .areAllHidden) ?? false
        self.syncDockedResize = try c.decodeIfPresent(Bool.self, forKey: .syncDockedResize) ?? false
        self.workspaceAnchor = try c.decodeIfPresent(WMVEC3.self, forKey: .workspaceAnchor)
            ?? WMVEC3(x: 0, y: 0.04, z: -0.04)
    }
}

struct WMPreset: Identifiable, Equatable, Codable {
    let id: String
    var name: String
    var mode: WMViewMode
    var createdAt: Date
    var updatedAt: Date
    var snapshot: WMLayoutSnapshot
}

/// Versioned root persistence document written atomically to disk.
struct WMPersistedStateV2: Equatable, Codable {
    static let currentSchemaVersion = 4

    var schemaVersion: Int = currentSchemaVersion
    var activeMode: WMViewMode = .tabletop
    var modeSnapshots: [String: WMLayoutSnapshot] = [:]
    var presets: [WMPreset] = []
}

extension WMPersistedStateV2 {
    private enum DecodeKeys: String, CodingKey {
        case schemaVersion, activeMode, modeSnapshots, presets
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DecodeKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.activeMode = try c.decodeIfPresent(WMViewMode.self, forKey: .activeMode) ?? .tabletop
        self.modeSnapshots = try c.decodeIfPresent([String: WMLayoutSnapshot].self, forKey: .modeSnapshots) ?? [:]
        self.presets = try c.decodeIfPresent([WMPreset].self, forKey: .presets) ?? []
    }
}
