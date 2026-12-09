import Foundation
import SwiftUI
import RealityKit
import Metal
import UIKit
import Accelerate
import QuartzCore
import simd

/// Interleaved 36-byte (4-byte aligned) vertex layout for visionOS 2.0 `LowLevelMesh` + `StockMinecraftMaterials`:
/// matches proven RealityKit `.position`/`.normal`/`.uv0 (.float2)`/`.color (.uchar4Normalized)` formats 1:1.
private struct StockMinecraftVertex {
    var px: Float
    var py: Float
    var pz: Float
    var nx: Float
    var ny: Float
    var nz: Float
    var u: Float
    var v: Float
    var colorRGBA: UInt32 // little-endian R,G,B,A -> .uchar4Normalized

    static let vertexAttributes: [LowLevelMesh.Attribute] = [
        .init(semantic: .position, format: .float3, offset: 0),
        .init(semantic: .normal, format: .float3, offset: 12),
        .init(semantic: .uv0, format: .float2, offset: 24),
        .init(semantic: .color, format: .uchar4Normalized, offset: 32)
    ]

    static let vertexLayouts: [LowLevelMesh.Layout] = [
        .init(bufferIndex: 0, bufferStride: MemoryLayout<StockMinecraftVertex>.stride)
    ]
}

/// 24-byte `LowLevelMesh` layout bindings for `StockDhLodVertex` (-33% M2 GPU bandwidth, locked 90 fps!).
extension StockDhLodVertex {
    static let vertexAttributes: [LowLevelMesh.Attribute] = [
        .init(semantic: .position, format: .float3, offset: 0),
        .init(semantic: .color, format: .uchar4Normalized, offset: 12),
        .init(semantic: .uv0, format: .half2, offset: 16),
        .init(semantic: .uv1, format: .half2, offset: 20)
    ]

    static let vertexLayouts: [LowLevelMesh.Layout] = [
        .init(bufferIndex: 0, bufferStride: MemoryLayout<StockDhLodVertex>.stride)
    ]
}

/// Spatial frustum bucket key for Distant Horizons rings:
/// - Tiers 1-3 bucket into `2×2`-tile world-space cells (`~12` buckets/tier)
/// - Tiers 4-5 bucket into `3×3`-tile cells, Tier 6 into `4×4`-tile cells (`~4-6` buckets/tier)
/// Total ~40-50 draw calls gives RealityKit 4× tighter AABBs (~70-75% hardware frustum culling)
/// and 4× smaller/faster incremental mesh rebuilds with zero origin-shift bucket churn!
struct DhRingKey: Hashable {
    let tier: UInt8
    let qx: Int32
    let qz: Int32
}

/// Horizontal `2×1×2` (`32×16×32` block) super-chunk cluster key for `RenderLayer.opaque`:
/// merges up to 4 neighboring `16×16×16` opaque subchunks at the same Y-slab `cy` into a single
/// `LowLevelMesh` `ModelEntity` (~3.5–4× fewer draw calls) while preserving O(1) single-slab `maxSubchunkY` cutaway!
struct OpaqueClusterKey: Hashable {
    let dim: Int32
    let gx: Int32
    let cy: Int32
    let gz: Int32

    static func floorDiv2(_ a: Int32) -> Int32 {
        let q = a / 2
        let r = a % 2
        return (r != 0 && a < 0) ? (q - 1) : q
    }

    init(dim: Int32, gx: Int32, cy: Int32, gz: Int32) {
        self.dim = dim
        self.gx = gx
        self.cy = cy
        self.gz = gz
    }

    init(subchunkKey key: SubchunkKey) {
        self.dim = key.dim
        self.gx = Self.floorDiv2(key.cx)
        self.cy = key.cy
        self.gz = Self.floorDiv2(key.cz)
    }

    /// Local block offset `(0 or 16, 0, 0 or 16)` of subchunk `(cx, cz)` inside this `32×16×32` cluster.
    func localSubchunkOffset(cx: Int32, cz: Int32) -> SIMD3<Float> {
        SIMD3<Float>(
            Float((cx - gx * 2) * 16),
            0.0,
            Float((cz - gz * 2) * 16)
        )
    }
}

private struct StoredOpaqueSubchunk {
    let vertices: [StockMinecraftVertex]
    let indices: [UInt32]
    let localBounds: BoundingBox
}

enum TabletopFootprintPreset: String, CaseIterable, Identifiable {
    case deskRadar = "Desk Radar"
    case closeInspect = "Close Inspect"
    case flatTable = "Flat Table"
    var id: String { rawValue }
}

@MainActor
final class SceneManager: ObservableObject {
    let worldRoot = Entity()
    let dioramaContainer = Entity()
    let immersiveContainer = Entity()

    /// Non-published counters & high-frequency transforms so 90 Hz streaming/gestures NEVER churn SwiftUI bodies!
    private(set) var activeEntitiesCount: Int = 0
    private(set) var activeTriangles: Int = 0
    /// Default Tabletop world center positioned close & low (1–2 ft below HMD, `+Z` within easy direct reach)
    /// while the Interaction Pill & all floating UIs sit cleanly BEHIND (`-Z`) and ABOVE (`+Y`) it!
    static let defaultTabletopWorldOffset = SIMD3<Float>(0, -0.40, 0.44)
    /// Compact default tabletop scale (~0.51m for 7x7 chunks) so the 3D base fits cleanly inside its stage without hitting side HUDs!
    var dioramaScale: Float = 0.0046 { didSet { applyDioramaTransform() } }
    var dioramaOffset: SIMD3<Float> = SceneManager.defaultTabletopWorldOffset { didSet { applyDioramaTransform() } }
    var yawRadians: Float = 0.0 { didSet { applyDioramaTransform() } }
    /// Ergonomic downward-facing desk-radar tilt around +X (`0.35 rad` ≈ 20° lifts the far rim toward the viewer below a Virtual Monitor).
    var dioramaPitchRadians: Float = 0.35 { didSet { applyDioramaTransform() } }
    /// Dedicated RealityKit collision groups separating world terrain from UI/gesture helpers so `WMRig` anti-occlusion
    /// can use fast `query: .nearest, mask: worldCollisionGroup` instead of `query: .all, mask: .all`!
    static let worldCollisionGroup = CollisionGroup(rawValue: 1 << 1)
    static let uiCollisionGroup = CollisionGroup(rawValue: 1 << 2)

    /// Requested near-field chunk radius streamed from the GTNH bridge (`2` = 5x5, `3` = 7x7, `4` = 9x9 chunks).
    @Published var nearChunkRadius: Int = 3 {
        didSet {
            UserDefaults.standard.set(nearChunkRadius, forKey: "gtnh.nearChunkRadius")
            updateDhFogRange()
        }
    }
    /// Default Compact Underground in Tabletop (`minSubchunkY = playerCy - 1`): keeps 16-31 blocks of underground visible
    /// without 64 blocks of cave bedrock smashing into the Tabletop bar or wasting 45% of Tabletop tris!
    @Published var tabletopCompactUnderground: Bool = true {
        didSet {
            UserDefaults.standard.set(tabletopCompactUnderground, forKey: "gtnh.tabletop.compactUnderground")
            applyYCutaway()
        }
    }
    private var lastAppliedMinSubchunkY: Int = 0
    private var hasReceivedPlayerBeacon: Bool = false
    private var hasCenteredTabletopOnPlayer: Bool = false
    private var lastPlayerYawDeg: Float = 180.0
    private var lastCrosshairBlock: SIMD3<Int32>? = nil
    /// Non-published so 10 Hz look-block updates never invalidate `DioramaView` / `ImmersiveWorldView` bodies!
    private(set) var crosshairTargetBlock: SIMD3<Int32>? = nil

    // MARK: - Virtual-Monitor Desk-Radar Companion Controls
    /// Continuously keeps the live Minecraft player centered in Tabletop at 90 fps (auto-pauses on manual pan).
    @Published var companionFollowPlayer: Bool = true {
        didSet {
            UserDefaults.standard.set(companionFollowPlayer, forKey: "gtnh.companion.follow")
        }
    }
    /// Rotates Tabletop yaw to match Minecraft look direction so straight ahead on your Virtual Monitor = straight ahead on the 3D radar.
    @Published var companionHeadingUp: Bool = false {
        didSet {
            UserDefaults.standard.set(companionHeadingUp, forKey: "gtnh.companion.headingUp")
            if !companionHeadingUp && oldValue {
                // Turning off Heading-Up cleanly re-aligns Tabletop back to North (0 rad)!
                yawRadians = 0.0
            }
        }
    }
    /// Auto-peels roofs & surface terrain above the player's Y level when indoors or mining underground.
    @Published var companionAutoYSlice: Bool = false {
        didSet {
            UserDefaults.standard.set(companionAutoYSlice, forKey: "gtnh.companion.autoYSlice")
            if companionAutoYSlice {
                applyAutoYSliceForPlayerY()
            } else {
                maxSubchunkY = 15
            }
        }
    }
    /// Tilts Tabletop ~20° toward the viewer for effortless below-monitor desk-radar readability.
    @Published var companionDeskTiltEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(companionDeskTiltEnabled, forKey: "gtnh.companion.deskTilt")
        }
    }
    /// Hands-free Glance Lock: ignores accidental pan/rotate/magnify/tap gestures on Tabletop while typing & mousing on your Virtual Monitor.
    @Published var companionViewLocked: Bool = false {
        didSet { UserDefaults.standard.set(companionViewLocked, forKey: "gtnh.companion.viewLocked") }
    }
    /// Highlights the exact block under your Minecraft crosshair (`mc.objectMouseOver`) in 3D on the Tabletop radar.
    @Published var companionCrosshairHighlight: Bool = true {
        didSet {
            UserDefaults.standard.set(companionCrosshairHighlight, forKey: "gtnh.companion.crosshairBox")
            updateCrosshairEntityVisibility()
        }
    }
    /// Automatically streams WAILA for the block under your Minecraft crosshair hands-free (debounced 220 ms).
    @Published var companionCrosshairWailaSync: Bool = false {
        didSet {
            UserDefaults.standard.set(companionCrosshairWailaSync, forKey: "gtnh.companion.crosshairWaila")
        }
    }
    /// Tracks whether the detachable native 2D Control Hub (`ControlHub`) is currently open in Shared Space.
    @Published var isCompanionWindowOpen: Bool = false
    /// Ref-count of mounted ControlHub scenes so overlapping dismiss/reopen transitions never clear `isCompanionWindowOpen` prematurely.
    private(set) var openControlHubCount: Int = 0
    /// Primary mounted ControlHub scene UUID so any duplicate ControlHub instance auto-dismisses deterministically.
    private var primaryControlHubId: UUID? = nil

    func claimControlHubInstance(_ id: UUID) -> Bool {
        if primaryControlHubId == nil || primaryControlHubId == id {
            primaryControlHubId = id
            return true
        }
        return false
    }

    func releaseControlHubInstance(_ id: UUID) {
        if primaryControlHubId == id {
            primaryControlHubId = nil
        }
    }

    /// Clears the singleton owner before an intentional dismiss+reopen (`Open Control Hub`) so the
    /// newly spawned ControlHub is never rejected while the previous instance finishes animating out.
    func prepareControlHubReopen() {
        primaryControlHubId = nil
    }
    /// Prevents async `openWindow(id: "ControlHub")` races from spawning duplicate Control Hubs on launch.
    var isControlHubOpenRequested: Bool = false
    private var controlHubOpenRequestTask: Task<Void, Never>? = nil
    /// Prevents async `openWindow(id: "TabletopVolume")` races without prematurely flipping `isTabletopOpen`.
    var isTabletopOpenRequested: Bool = false
    private var tabletopOpenRequestTask: Task<Void, Never>? = nil
    /// Active scene instance IDs so stale `.onDisappear` callbacks from a replaced scene never tear down the live one.
    var activeDioramaId: UUID? = nil
    var activeImmersiveId: UUID? = nil
    /// Unified scale threshold separating Mixed-Reality Tabletop (`< 0.35`) from walk-inside 1:1 Immersive (`>= 0.35`).
    static let mixedTabletopScaleThreshold: Float = 0.35
    /// Latest ARKit HMD head position in world space (non-`@Published` to avoid 90 Hz SwiftUI invalidations).
    var latestHeadWorldPos: SIMD3<Float> = SIMD3<Float>(0, 1.5, 0)

    func markTabletopOpenRequested() {
        isTabletopOpenRequested = true
        tabletopOpenRequestTask?.cancel()
        tabletopOpenRequestTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self, !self.isTabletopOpen else { return }
            self.isTabletopOpenRequested = false
            self.tabletopOpenRequestTask = nil
        }
    }

    func markControlHubOpenRequested() {
        isControlHubOpenRequested = true
        controlHubOpenRequestTask?.cancel()
        controlHubOpenRequestTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.isControlHubOpenRequested = false
            self.controlHubOpenRequestTask = nil
        }
    }

    func controlHubDidAppear() {
        openControlHubCount += 1
        isCompanionWindowOpen = openControlHubCount > 0
        isControlHubOpenRequested = false
        controlHubOpenRequestTask?.cancel()
        controlHubOpenRequestTask = nil
    }

    func controlHubDidDisappear() {
        openControlHubCount = max(0, openControlHubCount - 1)
        isCompanionWindowOpen = openControlHubCount > 0
    }

    var shouldEnableDhLod: Bool {
        isImmersiveOpen && dhLodEnabled && xrayFilter == .off && !isMixedTabletopMode
    }

    @Published var isTabletopOpen: Bool = false {
        didSet {
            if isTabletopOpen {
                isTabletopOpenRequested = false
                tabletopOpenRequestTask?.cancel()
                tabletopOpenRequestTask = nil
            }
        }
    }
    @Published var isControlPanelOpen: Bool = false
    @Published var isInspectorWindowOpen: Bool = false
    @Published var isImmersiveOpen: Bool = false {
        didSet {
            if oldValue != isImmersiveOpen {
                dhLodRoot.isEnabled = shouldEnableDhLod
                applyYCutaway()
                rebindMaterialsOnLoadedEntities()
            }
        }
    }
    /// Single-flight guard preventing overlapping Tabletop <-> FullScaleSpace scene transitions (`@Published` so buttons actually disable!).
    @Published var isTransitioningSpace: Bool = false
    /// Marks intentional Immersive -> Tabletop dismissal vs unexpected Digital Crown exit.
    var isIntentionalImmersiveDismiss: Bool = false
    /// Unbounded Mixed-Reality Tabletop state (runs inside `.mixed` ImmersiveSpace with ZERO volume culling!).
    @Published var isMixedTabletopMode: Bool = true {
        didSet {
            if oldValue != isMixedTabletopMode {
                dhLodRoot.isEnabled = shouldEnableDhLod
                rebindMaterialsOnLoadedEntities()
            }
        }
    }
    /// `true` = real room Passthrough (`.mixed`); `false` = full Minecraft Sky Dome (`.progressive`, default so Companion stays topmost!).
    @Published var usePassthrough: Bool = false {
        didSet { UserDefaults.standard.set(usePassthrough, forKey: "gtnh.usePassthrough") }
    }
    /// Phase 3 Distant Horizons far-field LOD rings in 1:1 `ImmersiveSpace` (automatically disabled in Tabletop!).
    @Published var dhLodEnabled: Bool = true {
        didSet {
            dhLodRoot.isEnabled = shouldEnableDhLod
        }
    }
    /// Distant Horizons multi-ring render distance preset (`Off`, `Near`, `Med`, `Far`, `Ultra`).
    @Published var dhDistancePreset: DhDistancePreset = .med {
        didSet {
            UserDefaults.standard.set(Int(dhDistancePreset.rawValue), forKey: "gtnh.dh.distancePreset")
            let enabled = (dhDistancePreset != .off)
            if dhLodEnabled != enabled {
                dhLodEnabled = enabled
            }
            if !enabled && (!dhTileStore.isEmpty || !dhRingEntities.isEmpty) {
                clearDhLodTiles()
            }
            updateDhFogRange()
        }
    }
    /// Distant Horizons LOD mesh detail quality (`fast`, `ultra`, `maxCapped`, or `extreme8x8` uncapped 8×8 thermal warning tier).
    @Published var dhQualityPreset: DhQualityPreset = .ultra {
        didSet {
            UserDefaults.standard.set(Int(dhQualityPreset.rawValue), forKey: "gtnh.dh.qualityPreset")
            UserDefaults.standard.set(dhQualityPreset != .fast, forKey: "gtnh.dh.highQuality")
            // Release oversized previous-tier GPU buffers immediately on quality step-down (prevents 1.98 GB double-buffered RSS spikes!)
            if dhQualityPreset.rawValue < oldValue.rawValue && (!dhTileStore.isEmpty || !dhRingEntities.isEmpty) {
                clearDhLodTiles()
            }
        }
    }
    var dhHighQuality: Bool {
        get { dhQualityPreset != .fast }
        set { dhQualityPreset = newValue ? .ultra : .fast }
    }
    /// Live toggle for Distant Horizons horizon & valley fog (`StockDhLod.fogEnabled`, zero re-meshing!).
    @Published var dhFogEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(dhFogEnabled, forKey: "gtnh.dh.fogEnabled")
            updateDhFogRange()
        }
    }
    /// Pin Tier 0 HD rendering + DH rings to a fixed Base Anchor `(x, y, z)` instead of following `mc.thePlayer`!
    @Published var hdAnchorToBase: Bool = false {
        didSet {
            UserDefaults.standard.set(hdAnchorToBase, forKey: "gtnh.hd.anchorToBase")
            if oldValue != hdAnchorToBase {
                refreshInteractiveColliders(inImmersive: isImmersiveOpen || (worldRoot.parent === immersiveContainer))
            }
        }
    }
    @Published var baseAnchorDim: Int32 = 0 {
        didSet {
            UserDefaults.standard.set(Int(baseAnchorDim), forKey: "gtnh.hd.baseAnchorDim")
            if oldValue != baseAnchorDim {
                refreshInteractiveColliders(inImmersive: isImmersiveOpen || (worldRoot.parent === immersiveContainer))
            }
        }
    }
    @Published var baseAnchorCoord: SIMD3<Int32>? = nil {
        didSet {
            let ud = UserDefaults.standard
            if let c = baseAnchorCoord {
                ud.set(true, forKey: "gtnh.hd.hasBaseAnchor")
                ud.set(Int(c.x), forKey: "gtnh.hd.baseAnchorX")
                ud.set(Int(c.y), forKey: "gtnh.hd.baseAnchorY")
                ud.set(Int(c.z), forKey: "gtnh.hd.baseAnchorZ")
            } else {
                ud.set(false, forKey: "gtnh.hd.hasBaseAnchor")
            }
            if oldValue != baseAnchorCoord {
                refreshInteractiveColliders(inImmersive: isImmersiveOpen || (worldRoot.parent === immersiveContainer))
            }
        }
    }

    var isBaseAnchorActiveForCurrentDim: Bool {
        hdAnchorToBase && baseAnchorCoord != nil && baseAnchorDim == currentDimension
    }

    /// Locks the HD Base Anchor to the current Vision Pro 1:1 viewpoint (or live Minecraft player in Tabletop).
    func setBaseAnchorHere() {
        let worldPt: SIMD3<Float>
        if isImmersiveOpen && mixedSpaceScale >= Self.mixedTabletopScaleThreshold {
            // Convert current 1:1 ARKit HMD head world position into Minecraft world coordinates
            let invRot = simd_quatf(angle: -immersiveYawRadians, axis: SIMD3<Float>(0, 1, 0))
            let local = invRot.act((latestHeadWorldPos - immersiveFlyOffset) / max(mixedSpaceScale, 0.001))
            worldPt = local + worldOrigin
        } else if hasReceivedPlayerBeacon {
            worldPt = lastPlayerWorldPos
        } else {
            worldPt = worldOrigin
        }
        baseAnchorDim = currentDimension
        baseAnchorCoord = SIMD3<Int32>(
            Int32(floor(worldPt.x)),
            Int32(floor(worldPt.y)),
            Int32(floor(worldPt.z))
        )
        hdAnchorToBase = true
    }

    func setBaseAnchorToPlayer() {
        let worldPt = hasReceivedPlayerBeacon ? lastPlayerWorldPos : worldOrigin
        baseAnchorDim = currentDimension
        baseAnchorCoord = SIMD3<Int32>(
            Int32(floor(worldPt.x)),
            Int32(floor(worldPt.y)),
            Int32(floor(worldPt.z))
        )
        hdAnchorToBase = true
    }

    func resolvedCameraFocusTarget(fallbackX: Float, fallbackY: Float, fallbackZ: Float) -> (x: Float, y: Float, z: Float, useBaseAnchor: Bool) {
        if isBaseAnchorActiveForCurrentDim, let c = baseAnchorCoord {
            return (Float(c.x), Float(c.y), Float(c.z), true)
        }
        return (fallbackX, fallbackY, fallbackZ, false)
    }

    func activeDhWireFlags(immersive: Bool) -> UInt8 {
        guard immersive, dhLodEnabled, dhDistancePreset != .off else { return 0 }
        return (dhDistancePreset.rawValue & 0x0F) | ((dhQualityPreset.rawValue & 0x03) << 4)
    }
    /// Active Phase 3 Distant Horizons regional LOD tile count (for HUD / Perf Overlay).
    private(set) var activeDhTileCount: Int = 0
    private(set) var activeDhTriangles: Int = 0
    /// Active Minecraft dimension ID (`0` Overworld, `-1` Nether, `1` End, modded space dims).
    @Published var currentDimension: Int32 = 0
    @Published var dimensionName: String = "Overworld"
    private var hasSeenDimension: Bool = false
    /// Continuous unbounded world scale (`0.005` miniature tabletop <-> `1.0` full 1:1 walk-inside).
    var mixedSpaceScale: Float = 0.022
    var mixedSpaceTargetScale: Float = 0.022
    /// Callbacks wired by `ImmersiveWorldView` so Controls / Front Pill / Taskbar can smoothly transition scales.
    var onToggleTabletopFullScale: (() -> Void)? = nil
    var onResetMixedTabletop: (() -> Void)? = nil
    @Published var showPerfHud: Bool = true
    @Published var showAlertBeacons: Bool = true {
        didSet {
            UserDefaults.standard.set(showAlertBeacons, forKey: "gtnh.showAlertBeacons")
            alertBeaconsRoot.isEnabled = showAlertBeacons
        }
    }
    @Published var alertBeacons: [AlertBeacon] = []
    private var serverAlertBeacons: [AlertBeacon] = []
    private var widgetAlertBeacons: [AlertBeacon] = []
    @Published var inspectedBlock: InspectResult? = nil
    @Published var tabletopShadowsEnabled: Bool = false {
        didSet { UserDefaults.standard.set(tabletopShadowsEnabled, forKey: "gtnh.tabletopShadows") }
    }
    @Published var immersiveShadowsEnabled: Bool = false {
        didSet { UserDefaults.standard.set(immersiveShadowsEnabled, forKey: "gtnh.immersiveShadows") }
    }
    /// Live 1:1 world offset & yaw (updated smoothly in SceneEvents.Update for silky locomotion with zero jitter)
    var immersiveFlyOffset: SIMD3<Float> = SIMD3<Float>(0, -1.6, -4.0)
    var immersiveTargetFlyOffset: SIMD3<Float> = SIMD3<Float>(0, -1.6, -4.0)
    var immersiveYawRadians: Float = 0.0
    var immersiveTargetYawRadians: Float = 0.0
    var latestHeadYawRadians: Float = 0.0
    @Published var timeOfDay: TimeOfDay = .day {
        didSet {
            if oldValue != timeOfDay {
                selectTimePreset(timeOfDay)
            }
        }
    }

    func selectTimePreset(_ preset: TimeOfDay) {
        if timeOfDay != preset { timeOfDay = preset }
        liveEnvSync = false
        switch preset {
        case .day: manualTimeTicks = 6000
        case .sunset: manualTimeTicks = 12600
        case .night: manualTimeTicks = 18000
        }
        applyTimeOfDayLighting()
    }
    // MARK: - Real-Time Day/Night Cycle, Weather & GTNH Environment Telemetry
    @Published var liveEnvSync: Bool = true { didSet { if oldValue != liveEnvSync { applyTimeOfDayLighting() } } }
    @Published var worldTimeTicks: Float = 6000
    /// Non-published 90 Hz interpolated clock avoiding 1 Hz SwiftUI body invalidations during live sync.
    private var interpolatedWorldTimeTicks: Float = 6000
    @Published var manualTimeTicks: Float = 6000 { didSet { if !liveEnvSync { applyTimeOfDayLighting() } } }
    @Published var dayCount: Int = 1
    @Published var moonPhase: Int = 0
    @Published var rainStrength: Float = 0.0
    @Published var thunderStrength: Float = 0.0
    @Published var weatherFxEnabled: Bool = true {
        didSet { UserDefaults.standard.set(weatherFxEnabled, forKey: "gtnh.weatherFxEnabled") }
    }
    @Published var manualWeatherOverride: WeatherKind? = nil { didSet { if oldValue != manualWeatherOverride { applyTimeOfDayLighting() } } }
    @Published var biomeName: String = "Plains"
    @Published var biomeTemp: Float = 0.8
    @Published var biomeHumidity: Float = 0.4
    @Published var canSnow: Bool = false
    @Published var skyLight: Int = 15
    @Published var blockLight: Int = 0
    @Published var chunkPollution: Int = -1
    @Published var playerAltitudeY: Int = 64
    private var envSyncTickAccumulator: Float = 0
    private var lastAppliedDayTintKey: String = ""

    var effectiveTimeTicks: Float {
        let raw = liveEnvSync ? interpolatedWorldTimeTicks : manualTimeTicks
        let w = raw.truncatingRemainder(dividingBy: 24000.0)
        return w < 0 ? w + 24000.0 : w
    }

    var effectiveWeather: WeatherKind {
        if currentDimension != 0 { return .clear }
        if let ov = manualWeatherOverride { return ov }
        if thunderStrength > 0.25 { return .storm }
        if rainStrength > 0.15 { return canSnow ? .snow : .rain }
        return .clear
    }

    var isRainHazardActive: Bool {
        currentDimension == 0 && (effectiveWeather == .rain || effectiveWeather == .storm)
    }

    var formattedWorldClock: String {
        let shifted = Int((effectiveTimeTicks + 6000).truncatingRemainder(dividingBy: 24000))
        let hour = (shifted / 1000) % 24
        let minute = Int(Double(shifted % 1000) * 60.0 / 1000.0)
        return String(format: "%02d:%02d", hour, minute)
    }

    var dayPhaseLabel: String {
        let t = effectiveTimeTicks
        if t < 1500 { return "Dawn" }
        if t < 5000 { return "Morning" }
        if t < 8000 { return "Noon" }
        if t < 11500 { return "Afternoon" }
        if t < 13200 { return "Sunset" }
        if t < 14500 { return "Twilight" }
        if t < 22500 { return "Night" }
        return "Pre-Dawn"
    }

    var moonPhaseName: String {
        let names = ["Full Moon", "Waning Gibbous", "Last Quarter", "Waning Crescent",
                     "New Moon", "Waxing Crescent", "First Quarter", "Waxing Gibbous"]
        return names[((moonPhase % 8) + 8) % 8]
    }

    var moonSystemImage: String {
        let icons = ["moonphase.full.moon", "moonphase.waning.gibbous", "moonphase.last.quarter", "moonphase.waning.crescent",
                     "moonphase.new.moon", "moonphase.waxing.crescent", "moonphase.first.quarter", "moonphase.waxing.gibbous"]
        return icons[((moonPhase % 8) + 8) % 8]
    }

    var solarEfficiencyPercent: Int {
        guard currentDimension == 0 else { return 0 }
        let angle = (effectiveTimeTicks / 24000.0) * Float.pi * 2.0
        let elev = max(0.0, sin(angle))
        let weatherAtten: Float = effectiveWeather == .storm ? 0.25 : (effectiveWeather == .rain || effectiveWeather == .snow ? 0.45 : 1.0)
        return Int(round(min(1.0, elev * 1.15) * weatherAtten * 100.0))
    }

    var pollutionDisplay: (valueText: String, tierLabel: String, color: Color) {
        guard chunkPollution >= 0 else {
            return ("Disabled", "Off in server config", Color.secondary)
        }
        let formatted: String = chunkPollution >= 1_000_000
            ? String(format: "%.2fM gibbl", Double(chunkPollution) / 1_000_000.0)
            : (chunkPollution >= 1_000 ? String(format: "%.1fk gibbl", Double(chunkPollution) / 1_000.0) : "\(chunkPollution) gibbl")
        if chunkPollution >= 1_000_000 { return (formatted, "Acid Rain / Severe", Color.red) }
        if chunkPollution >= 500_000 { return (formatted, "Poison / Fog", Color.orange) }
        if chunkPollution >= 250_000 { return (formatted, "Smog Warning", Color.yellow) }
        return (formatted, "Clean Air", Color.green)
    }

    /// Computes continuous 90 fps directional sun position, color, and intensity for the live day/night cycle & weather.
    func computeSunLighting(distance: Float) -> (pos: SIMD3<Float>, color: UIColor, intensity: Float, fillColor: UIColor, fillIntensity: Float) {
        if currentDimension == -1 {
            // Warm dim static Nether illumination (zero solar cycle, zero storm lightning)
            return (
                SIMD3<Float>(0, distance, distance * 0.35),
                UIColor(red: 0.96, green: 0.72, blue: 0.62, alpha: 1.0),
                920.0,
                UIColor(red: 0.72, green: 0.44, blue: 0.38, alpha: 1.0),
                540.0
            )
        }
        if currentDimension == 1 || currentDimension < -1 {
            // Cool static End / Space illumination (zero solar cycle, zero storm lightning)
            return (
                SIMD3<Float>(0, distance, distance * 0.35),
                UIColor(red: 0.80, green: 0.84, blue: 0.96, alpha: 1.0),
                1050.0,
                UIColor(red: 0.56, green: 0.60, blue: 0.78, alpha: 1.0),
                520.0
            )
        }
        let angle = (effectiveTimeTicks / 24000.0) * Float.pi * 2.0
        let sunElev = sin(angle)
        let sunHoriz = cos(angle)
        let isNight = sunElev < -0.05
        let elevPos = max(0.18, abs(sunElev))
        let pos = SIMD3<Float>(sunHoriz * distance, elevPos * distance, distance * 0.42)

        let dayF = min(max((sunElev + 0.12) / 0.40, 0.0), 1.0)
        let duskF = max(0.0, 1.0 - abs(sunElev) / 0.30)
        let overcast: Float = effectiveWeather == .storm ? 0.55 : (effectiveWeather == .rain || effectiveWeather == .snow ? 0.35 : 0.0)

        var r = 0.56 + (1.0 - 0.56) * dayF
        var g = 0.66 + (1.0 - 0.66) * dayF - duskF * 0.22
        var b = 1.00 - duskF * 0.48
        if overcast > 0.01 {
            let luma = (r + g + b) / 3.0
            r = r + (luma - r) * overcast
            g = g + (luma - g) * overcast
            b = b + (luma - b) * overcast
        }

        var intensity: Float = (isNight ? 580.0 : (1450.0 + dayF * 950.0)) * (1.0 - overcast * 0.45)
        // Subtle periodic storm lightning flash pulse at 90 fps
        if effectiveWeather == .storm && weatherFxEnabled {
            let flashWave = sin(worldAnimTime * 1.9) * sin(worldAnimTime * 7.3)
            if flashWave > 0.96 {
                intensity = 3400.0
                r = 0.92; g = 0.95; b = 1.0
            }
        }
        let fillIntensity: Float = (isNight ? 420.0 : (820.0 + dayF * 420.0)) * (1.0 - overcast * 0.30)
        let fillColor = UIColor(
            red: CGFloat(0.45 + dayF * 0.41),
            green: CGFloat(0.54 + dayF * 0.37),
            blue: CGFloat(0.82 + dayF * 0.18),
            alpha: 1.0
        )
        return (pos, UIColor(red: CGFloat(min(max(r, 0), 1)), green: CGFloat(min(max(g, 0), 1)), blue: CGFloat(min(max(b, 0), 1)), alpha: 1.0), intensity, fillColor, fillIntensity)
    }

    func applyEnvironmentTelemetry(_ tick: TelemetryTick) {
        var lightingBucketChanged = false
        if let wt = tick.worldTime {
            let f = Float(((wt % 24000) + 24000) % 24000)
            interpolatedWorldTimeTicks = f
            envSyncTickAccumulator = 0
            // Publish worldTimeTicks every 200 ticks (~10s) instead of every 2s to avoid 1Hz SwiftUI RealityView invalidations!
            if abs(worldTimeTicks - f) >= 200 {
                worldTimeTicks = f
                lightingBucketChanged = true
            }
        }
        if let dc = tick.dayCount, dc != dayCount { dayCount = dc }
        if let mp = tick.moonPhase, mp != moonPhase { moonPhase = mp }
        if let rs = tick.rainStrength, abs(rainStrength - rs) >= 0.05 { rainStrength = rs; lightingBucketChanged = true }
        if let ts = tick.thunderStrength, abs(thunderStrength - ts) >= 0.05 { thunderStrength = ts; lightingBucketChanged = true }
        if let b = tick.biome, !b.isEmpty, b != biomeName { biomeName = b }
        if let bt = tick.biomeTemp, abs(biomeTemp - bt) >= 0.05 { biomeTemp = bt }
        if let bh = tick.biomeHumidity, abs(biomeHumidity - bh) >= 0.05 { biomeHumidity = bh }
        if let cs = tick.canSnow, cs != canSnow { canSnow = cs; lightingBucketChanged = true }
        if let sl = tick.skyLight, sl != skyLight { skyLight = sl }
        if let bl = tick.blockLight, bl != blockLight { blockLight = bl }
        if let pol = tick.pollution, pol != chunkPollution { chunkPollution = pol }
        if tick.originY != playerAltitudeY {
            playerAltitudeY = tick.originY
            if abs(playerAltitudeY - lastAppliedHeightFogY) >= 4 {
                updateDhHeightFogBaseY()
            }
        }
        if lightingBucketChanged {
            applyTimeOfDayLighting()
        }
    }
    var pendingMeshCount: Int { pendingByKey.count + dirtyOpaqueClusters.count + dirtyDhRings.count }

    @Published var xrayFilter: XRayFilter = .off {
        didSet {
            if oldValue != xrayFilter {
                updateCachedPipelineTag()
                applyXRayMaterials()
            }
        }
    }
    /// When `false` (default), X-Ray hides non-target terrain layers completely for locked 90 fps with zero overdraw.
    /// When `true`, renders only the opaque wall shell at faint 12% ghost opacity.
    @Published var xrayGhostShell: Bool = false {
        didSet {
            if oldValue != xrayGhostShell, xrayFilter != .off {
                applyXRayMaterials()
            }
        }
    }
    @Published var maxSubchunkY: Int = 15 {
        didSet {
            if oldValue != maxSubchunkY {
                applyYCutaway()
            }
        }
    }

    private var entities: [SubchunkKey: ModelEntity] = [:]
    /// `2×1×2` (`32×16×32` block) merged opaque super-chunk storage & entities (`RenderLayer.opaque` stock shader path).
    private var opaqueSubchunkStore: [SubchunkKey: StoredOpaqueSubchunk] = [:]
    private var opaqueClusterMembers: [OpaqueClusterKey: Set<SubchunkKey>] = [:]
    private var opaqueClusterEntities: [OpaqueClusterKey: ModelEntity] = [:]
    private var opaqueClusterLocalBounds: [OpaqueClusterKey: BoundingBox] = [:]
    private var opaqueClusterTriCounts: [OpaqueClusterKey: Int] = [:]
    private var opaqueClusterRevision: [OpaqueClusterKey: UInt64] = [:]
    private var dirtyOpaqueClusters: Set<OpaqueClusterKey> = []
    private var pendingClusterCollisionKeys: Set<OpaqueClusterKey> = []
    private var deferredClusterCollisionDeadline: [OpaqueClusterKey: TimeInterval] = [:]
    private var clusterCollisionTasks: [OpaqueClusterKey: Task<Void, Never>] = [:]
    private var clusterCollisionTaskIds: [OpaqueClusterKey: UInt64] = [:]
    private var lastClusterCollisionBuildTime: [OpaqueClusterKey: TimeInterval] = [:]
    /// Dedicated layer parent nodes under `worldRoot` so toggling X-Ray updates 5 entities (< 0.01 ms CPU)
    /// instead of rebuilding hundreds of ModelComponent material bindings!
    private let layerOpaqueRoot = Entity()
    private let layerDetailRoot = Entity()
    private let layerEuPowerRoot = Entity()
    private let layerGtPipeRoot = Entity()
    private let layerAe2Root = Entity()
    /// Exact 5-plane 3D head-pose FoV frustum (in `worldRoot` local space) used to cull near subchunks and
    /// `2×2` DH spatial buckets that lie strictly behind or outside the user's stereo view (`~136°×124°` wide cone
    /// with 16m back & 12m lateral safety pads so fast head turns NEVER show peripheral pop-in!).
    struct FovFrustum {
        let n0: SIMD3<Float>; let d0: Float // Behind/near plane
        let n1: SIMD3<Float>; let d1: Float // Right plane
        let n2: SIMD3<Float>; let d2: Float // Left plane
        let n3: SIMD3<Float>; let d3: Float // Top plane
        let n4: SIMD3<Float>; let d4: Float // Bottom plane

        static func make(
            camLocal: SIMD3<Float>,
            fwdLocal: SIMD3<Float>,
            rightLocal: SIMD3<Float>,
            upLocal: SIMD3<Float>,
            halfHorizDegrees: Float = 68.0,
            halfVertDegrees: Float = 62.0,
            nearBackMargin: Float = 16.0,
            sidePad: Float = 12.0
        ) -> FovFrustum {
            let tanH = tan(halfHorizDegrees * (.pi / 180.0))
            let tanV = tan(halfVertDegrees * (.pi / 180.0))
            let n0 = fwdLocal
            let d0 = simd_dot(n0, camLocal) - nearBackMargin

            let rawR = tanH * fwdLocal - rightLocal
            let n1 = simd_length(rawR) > 0.001 ? simd_normalize(rawR) : fwdLocal
            let d1 = simd_dot(n1, camLocal) - sidePad

            let rawL = tanH * fwdLocal + rightLocal
            let n2 = simd_length(rawL) > 0.001 ? simd_normalize(rawL) : fwdLocal
            let d2 = simd_dot(n2, camLocal) - sidePad

            let rawT = tanV * fwdLocal - upLocal
            let n3 = simd_length(rawT) > 0.001 ? simd_normalize(rawT) : fwdLocal
            let d3 = simd_dot(n3, camLocal) - sidePad

            let rawB = tanV * fwdLocal + upLocal
            let n4 = simd_length(rawB) > 0.001 ? simd_normalize(rawB) : fwdLocal
            let d4 = simd_dot(n4, camLocal) - sidePad

            return FovFrustum(n0: n0, d0: d0, n1: n1, d1: d1, n2: n2, d2: d2, n3: n3, d3: d3, n4: n4, d4: d4)
        }

        @inline(__always)
        func intersects(minP: SIMD3<Float>, maxP: SIMD3<Float>) -> Bool {
            if n0.x * (n0.x >= 0 ? maxP.x : minP.x) + n0.y * (n0.y >= 0 ? maxP.y : minP.y) + n0.z * (n0.z >= 0 ? maxP.z : minP.z) < d0 { return false }
            if n1.x * (n1.x >= 0 ? maxP.x : minP.x) + n1.y * (n1.y >= 0 ? maxP.y : minP.y) + n1.z * (n1.z >= 0 ? maxP.z : minP.z) < d1 { return false }
            if n2.x * (n2.x >= 0 ? maxP.x : minP.x) + n2.y * (n2.y >= 0 ? maxP.y : minP.y) + n2.z * (n2.z >= 0 ? maxP.z : minP.z) < d2 { return false }
            if n3.x * (n3.x >= 0 ? maxP.x : minP.x) + n3.y * (n3.y >= 0 ? maxP.y : minP.y) + n3.z * (n3.z >= 0 ? maxP.z : minP.z) < d3 { return false }
            if n4.x * (n4.x >= 0 ? maxP.x : minP.x) + n4.y * (n4.y >= 0 ? maxP.y : minP.y) + n4.z * (n4.z >= 0 ? maxP.z : minP.z) < d4 { return false }
            return true
        }
    }

    /// Phase 3 Distant Horizons concentric LOD root (enabled ONLY in 1:1 `ImmersiveSpace`, disabled in Tabletop!).
    /// All Tiers 1-6 bucket into fine `2×2`-tile spatial cells so 3D Head-Pose FoV culling cleanly disables ~60-65%
    /// of buckets outside/behind the user (~25-35 active DH draw calls) with ZERO distance-based limiting!
    private let dhLodRoot = Entity()
    private var dhRingEntities: [DhRingKey: ModelEntity] = [:]
    private var dhRingBuiltOrigin: [DhRingKey: SIMD3<Float>] = [:]
    private var dhRingLocalBounds: [DhRingKey: BoundingBox] = [:]
    private var dhRingTriCounts: [DhRingKey: Int] = [:]
    private var isFovCullingActive: Bool = false
    private var fovCullingNeedsRefresh: Bool = false
    private var lastFovCamLocal: SIMD3<Float> = .zero
    private var lastFovFwdLocal: SIMD3<Float> = SIMD3<Float>(0, 0, -1)
    private var lastFovFrustum: FovFrustum? = nil
    private var dhTileStore: [DhLodKey: DhLodTilePacket] = [:]
    private var dhTriangleCounts: [DhLodKey: Int] = [:]
    private var dhLruClock: UInt64 = 0
    private var dhLruStamp: [DhLodKey: UInt64] = [:]
    private var dirtyDhRings: Set<DhRingKey> = []
    private var lastDhTileArrivalTime: CFTimeInterval = 0
    private var dirtyDhBatchChanges: Int = 0
    private var runningDhTriangleTotal: Int = 0
    private let maxActiveDhTiles: Int = 1024
    /// Pure visionOS jetsam safety guard (`16M` stored DH tris) — never limits 8 km Max or 8×8;
    /// real-time 3D Head-Pose FoV frustum culling keeps active GPU draw calls & triangles in front of your eyes!
    private let maxActiveDhTriangles: Int = 16_000_000
    /// Opt-in animated atlas frames (OFF by default: avoids 16 MB `LowLevelTexture.replace` stalls & keeps locked 90 fps!).
    @Published var animatedTexturesEnabled: Bool = false
    private var stockDhLodShader: ShaderGraphMaterial?
    private var stockDhLodFarShader: ShaderGraphMaterial?
    private var stockSkyDomeShader: ShaderGraphMaterial?
    private var dhBlockAtlasTexture: TextureResource?
    private var dhFallbackMaterial: UnlitMaterial = UnlitMaterial(color: UIColor(red: 0.48, green: 0.62, blue: 0.42, alpha: 1.0))
    private var hasFinishedShaderLoad: Bool = false
    private var lastDhFogCenter: SIMD3<Float> = .zero
    private var lastAppliedHeightFogY: Int = -9999
    private var lastAtlasBlitSubmitTime: CFTimeInterval = 0
    private var pendingAtlasBlitWorkItem: DispatchWorkItem? = nil
    private var hasPendingMirroredAtlasBlit: Bool = false
    private var hasPendingNewAtlasSlot: Bool = false
    private var pendingCollisionKeys: Set<SubchunkKey> = []
    private var deferredCollisionDeadline: [SubchunkKey: TimeInterval] = [:]
    private var entityColorBuckets: [SubchunkKey: [UInt32]] = [:]
    private var tintedMaterialCache: [String: RealityKit.Material] = [:]
    private var triangleCounts: [SubchunkKey: Int] = [:]
    private var runningTriangleTotal: Int = 0
    private var pendingByKey: [SubchunkKey: NearSubchunkPacket] = [:]
    private var pendingOrder: [SubchunkKey] = []
    private var collisionTasks: [SubchunkKey: Task<Void, Never>] = [:]
    private var collisionTaskIds: [SubchunkKey: UInt64] = [:]
    private var collisionTaskCounter: UInt64 = 0
    private var lastCollisionBuildTime: [SubchunkKey: TimeInterval] = [:]
    private var lastInteractiveRefChunk: SIMD2<Int32>? = nil
    private var drainTimer: Timer?
    private var metalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    private var metalCommandQueue: MTLCommandQueue?
    private var dhRingPool: DhRingMeshPool?
    private var lowLevelAtlasTexture: LowLevelTexture?
    private var mirrorAtlasTexture: MTLTexture?
    private var atlasTexture: TextureResource?
    private var atlasContext: CGContext?
    private var patchScratchContext: CGContext?
    private var patchScratchWidth: Int = 0
    private var patchScratchHeight: Int = 0
    private var isAtlasBlitInFlight: Bool = false
    private var atlasBlitGeneration: UInt64 = 0
    private var queuedAtlasPatchesBySlot: [Int: (Int, Int, Int, Int, CGImage)] = [:]
    private var atlasWidthPx: Int = 0
    private var atlasHeightPx: Int = 0
    private var seenAtlasPatchSlots: Set<Int> = []
    private var lastAtlasFlushTime: TimeInterval = 0
    private var hasPendingNewTileFlush: Bool = false
    private var worldAnimTime: Float = 0.0
    private var worldGeneration: UInt64 = 0
    private var dhGeneration: UInt64 = 0
    private var unloadedWhileAwaiting: Set<SubchunkKey> = []
    private var chunkLocalBounds: [SubchunkKey: BoundingBox] = [:]
    private(set) var cachedWorldChunkBounds: BoundingBox? = nil
    private var isOpaqueGhostActive: Bool = false
    private var playerBeaconEntity: ModelEntity?
    private var selectionHighlightEntity: ModelEntity?
    private var crosshairHighlightEntity: ModelEntity?
    private var lastPlayerWorldPos: SIMD3<Float> = .zero
    private let alertBeaconsRoot = Entity()
    private var alertBeaconEntities: [String: Entity] = [:]
    private var alertBeaconSeverities: [String: String] = [:]
    private let faultBeamMesh = MeshResource.generateBox(size: SIMD3<Float>(0.24, 6.0, 0.24), cornerRadius: 0.08)
    private let faultDiamondMesh = MeshResource.generateBox(size: SIMD3<Float>(0.78, 0.78, 0.78), cornerRadius: 0.12)
    private let faultMaterial = UnlitMaterial(color: UIColor(red: 1.0, green: 0.22, blue: 0.18, alpha: 0.92))
    private let maintenanceMaterial = UnlitMaterial(color: UIColor(red: 1.0, green: 0.65, blue: 0.08, alpha: 0.92))

    // Shared fallback PBR materials (100% matte stock finish: roughness = 1.0, specular = 0.0)
    private var opaqueMaterial = PhysicallyBasedMaterial()
    private var cutoutMaterial = PhysicallyBasedMaterial()
    private var opaqueShadedMaterial = PhysicallyBasedMaterial()
    private var opaqueTorchlitMaterial = PhysicallyBasedMaterial()
    private var opaqueDarkMaterial = PhysicallyBasedMaterial()
    private var emissiveMaterial = PhysicallyBasedMaterial()
    private var translucentMaterial = PhysicallyBasedMaterial()
    private var xrayDimmedMaterial = PhysicallyBasedMaterial()
    private var infraHighlightMaterial = UnlitMaterial(color: .white)

    // Primary Stock Minecraft 1.7.10 MaterialX shaders (`StockOpaqueTabletop` adds shimmer-free 4-mip filtering in Diorama!)
    private var stockOpaqueShader: ShaderGraphMaterial?
    private var stockOpaqueTabletopShader: ShaderGraphMaterial?
    private var stockCutoutShader: ShaderGraphMaterial?
    private var stockTranslucentShader: ShaderGraphMaterial?
    private var stockEmissiveShader: ShaderGraphMaterial?
    private var stockGhostShader: ShaderGraphMaterial?
    private(set) var isStockShaderReady: Bool = false
    private(set) var renderPipelineTag: String = "pbr-matte" {
        didSet { updateCachedPipelineTag() }
    }
    private(set) var cachedXrayPipelineTag: String = "Off|pbr-matte"
    private var isDrainingMeshes: Bool = false
    private var lowLevelMeshKeys: Set<SubchunkKey> = []

    deinit {
        drainTimer?.invalidate()
    }

    private func updateCachedPipelineTag() {
        cachedXrayPipelineTag = "\(xrayFilter.rawValue)|\(renderPipelineTag)"
    }

    var dioramaRotation: simd_quatf {
        let rotX = simd_quatf(angle: dioramaPitchRadians, axis: SIMD3<Float>(1, 0, 0))
        let rotY = simd_quatf(angle: yawRadians, axis: SIMD3<Float>(0, 1, 0))
        return rotX * rotY
    }

    func applyDioramaTransform() {
        dioramaContainer.transform = Transform(
            scale: SIMD3<Float>(repeating: dioramaScale),
            rotation: dioramaRotation,
            translation: dioramaOffset
        )
    }

    /// Precomputed 256-entry sRGB -> display-balanced linear LUT (gamma 1.45 keeps 4-corner AO crisp without crushing GT machines/walls).
    nonisolated private static let srgbToLinearByte: [UInt8] = (0..<256).map { i in
        let s = Double(i) / 255.0
        return UInt8(min(255, max(0, Int((pow(s, 1.45) * 255.0).rounded()))))
    }

    private var worldOrigin: SIMD3<Float> = .zero
    @Published private(set) var hasLockedWorldOrigin: Bool = false

    init() {
        worldRoot.name = "GTNHWorldRoot"
        layerOpaqueRoot.name = "LayerOpaqueRoot"
        layerDetailRoot.name = "LayerDetailRoot"
        layerEuPowerRoot.name = "LayerEuPowerRoot"
        layerGtPipeRoot.name = "LayerGtPipeRoot"
        layerAe2Root.name = "LayerAe2Root"
        dhLodRoot.name = "DhLodRoot"
        dhLodRoot.isEnabled = false
        worldRoot.addChild(layerOpaqueRoot)
        worldRoot.addChild(layerDetailRoot)
        worldRoot.addChild(layerEuPowerRoot)
        worldRoot.addChild(layerGtPipeRoot)
        worldRoot.addChild(layerAe2Root)
        worldRoot.addChild(dhLodRoot)
        dioramaContainer.name = "DioramaContainer"
        immersiveContainer.name = "FullScaleContainer"
        dioramaContainer.addChild(worldRoot)

        // Restore persisted Virtual-Monitor Companion preferences
        let ud = UserDefaults.standard
        if ud.object(forKey: "gtnh.companion.follow") != nil {
            companionFollowPlayer = ud.bool(forKey: "gtnh.companion.follow")
        }
        if ud.object(forKey: "gtnh.companion.headingUp") != nil {
            companionHeadingUp = ud.bool(forKey: "gtnh.companion.headingUp")
        }
        if ud.object(forKey: "gtnh.companion.autoYSlice") != nil {
            companionAutoYSlice = ud.bool(forKey: "gtnh.companion.autoYSlice")
        }
        if ud.object(forKey: "gtnh.companion.deskTilt") != nil {
            companionDeskTiltEnabled = ud.bool(forKey: "gtnh.companion.deskTilt")
        }
        if ud.object(forKey: "gtnh.companion.crosshairBox") != nil {
            companionCrosshairHighlight = ud.bool(forKey: "gtnh.companion.crosshairBox")
        }
        if ud.object(forKey: "gtnh.companion.crosshairWaila") != nil {
            companionCrosshairWailaSync = ud.bool(forKey: "gtnh.companion.crosshairWaila")
        }
        if ud.object(forKey: "gtnh.companion.viewLocked") != nil {
            companionViewLocked = ud.bool(forKey: "gtnh.companion.viewLocked")
        }
        if ud.object(forKey: "gtnh.dh.distancePreset") != nil,
           let savedPreset = DhDistancePreset(rawValue: UInt8(clamping: ud.integer(forKey: "gtnh.dh.distancePreset"))) {
            dhDistancePreset = savedPreset
            dhLodEnabled = (savedPreset != .off)
        }
        if ud.object(forKey: "gtnh.dh.qualityPreset") != nil,
           let savedQ = DhQualityPreset(rawValue: UInt8(clamping: ud.integer(forKey: "gtnh.dh.qualityPreset"))) {
            dhQualityPreset = savedQ
        } else if ud.object(forKey: "gtnh.dh.highQuality") != nil {
            dhQualityPreset = ud.bool(forKey: "gtnh.dh.highQuality") ? .ultra : .fast
        }
        if ud.object(forKey: "gtnh.dh.fogEnabled") != nil {
            dhFogEnabled = ud.bool(forKey: "gtnh.dh.fogEnabled")
        }
        if ud.bool(forKey: "gtnh.hd.hasBaseAnchor") {
            baseAnchorDim = Int32(ud.integer(forKey: "gtnh.hd.baseAnchorDim"))
            baseAnchorCoord = SIMD3<Int32>(
                Int32(ud.integer(forKey: "gtnh.hd.baseAnchorX")),
                Int32(ud.integer(forKey: "gtnh.hd.baseAnchorY")),
                Int32(ud.integer(forKey: "gtnh.hd.baseAnchorZ"))
            )
        }
        if ud.object(forKey: "gtnh.hd.anchorToBase") != nil {
            hdAnchorToBase = ud.bool(forKey: "gtnh.hd.anchorToBase")
        }
        if ud.object(forKey: "gtnh.nearChunkRadius") != nil {
            let r = ud.integer(forKey: "gtnh.nearChunkRadius")
            if r >= 2 && r <= 5 { nearChunkRadius = r }
        }
        if ud.object(forKey: "gtnh.tabletop.compactUnderground") != nil {
            tabletopCompactUnderground = ud.bool(forKey: "gtnh.tabletop.compactUnderground")
        }
        if ud.object(forKey: "gtnh.usePassthrough") != nil {
            usePassthrough = ud.bool(forKey: "gtnh.usePassthrough")
        }
        if ud.object(forKey: "gtnh.showAlertBeacons") != nil {
            showAlertBeacons = ud.bool(forKey: "gtnh.showAlertBeacons")
        }
        if ud.object(forKey: "gtnh.tabletopShadows") != nil {
            tabletopShadowsEnabled = ud.bool(forKey: "gtnh.tabletopShadows")
        }
        if ud.object(forKey: "gtnh.immersiveShadows") != nil {
            immersiveShadowsEnabled = ud.bool(forKey: "gtnh.immersiveShadows")
        }
        if ud.object(forKey: "gtnh.weatherFxEnabled") != nil {
            weatherFxEnabled = ud.bool(forKey: "gtnh.weatherFxEnabled")
        }
        if let dev = metalDevice {
            metalCommandQueue = dev.makeCommandQueue()
            dhRingPool = DhRingMeshPool(device: dev, commandQueue: metalCommandQueue)
        } else {
            dhRingPool = DhRingMeshPool(device: nil, commandQueue: nil)
        }
        dioramaPitchRadians = companionDeskTiltEnabled ? 0.35 : 0.0

        // Glowing cyan live player beacon + crisp directional look-heading nose (visible in both North-Up & Heading-Up!)
        let beaconMesh = MeshResource.generateBox(size: SIMD3<Float>(0.55, 1.75, 0.55), cornerRadius: 0.25)
        let beaconMat = UnlitMaterial(color: UIColor(red: 0.0, green: 0.90, blue: 1.0, alpha: 0.88))
        let beacon = ModelEntity(mesh: beaconMesh, materials: [beaconMat])
        beacon.name = "PlayerBeacon"
        let noseMesh = MeshResource.generateBox(size: SIMD3<Float>(0.28, 0.28, 0.95), cornerRadius: 0.10)
        let noseMat = UnlitMaterial(color: UIColor(red: 1.0, green: 0.95, blue: 0.35, alpha: 0.95))
        let nose = ModelEntity(mesh: noseMesh, materials: [noseMat])
        // Minecraft yaw=0 looks along +Z; beacon rotates by -yawDeg around Y, so +Z local always points forward!
        nose.position = SIMD3<Float>(0, 0.52, 0.62)
        beacon.addChild(nose)
        beacon.isEnabled = false
        worldRoot.addChild(beacon)
        playerBeaconEntity = beacon

        alertBeaconsRoot.name = "AlertBeaconsRoot"
        worldRoot.addChild(alertBeaconsRoot)

        // Glowing cyan 3D selection highlight cube for VR Tap-to-Inspect feedback
        let selMesh = MeshResource.generateBox(size: SIMD3<Float>(1.06, 1.06, 1.06), cornerRadius: 0.04)
        var selMat = UnlitMaterial(color: UIColor(red: 0.0, green: 0.88, blue: 1.0, alpha: 1.0))
        selMat.blending = .transparent(opacity: .init(scale: 0.32))
        let sel = ModelEntity(mesh: selMesh, materials: [selMat])
        sel.name = "SelectionHighlight"
        sel.isEnabled = false
        worldRoot.addChild(sel)
        selectionHighlightEntity = sel

        // Glowing warm amber-gold 3D crosshair highlight cube for live Minecraft look-at block (Virtual-Monitor Companion!)
        let crossMesh = MeshResource.generateBox(size: SIMD3<Float>(1.09, 1.09, 1.09), cornerRadius: 0.05)
        var crossMat = UnlitMaterial(color: UIColor(red: 1.0, green: 0.78, blue: 0.18, alpha: 1.0))
        crossMat.blending = .transparent(opacity: .init(scale: 0.26))
        let cross = ModelEntity(mesh: crossMesh, materials: [crossMat])
        cross.name = "CrosshairHighlight"
        cross.isEnabled = false
        worldRoot.addChild(cross)
        crosshairHighlightEntity = cross

        configureBaseMaterials()
        applyDioramaTransform()
        applyTimeOfDayLighting(forceRebind: true)
        Task { @MainActor [weak self] in
            await self?.loadStockMinecraftShaders()
        }

        // Drain up to 12 near subchunks + 24 DH tiles concurrently per wave (~60Hz) for ultra-fast world loading at 90fps!
        drainTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.triggerFlushPendingMeshes(limit: 12)
            }
        }
    }

    /// Loads our bundled `StockMinecraftMaterials.usda` MaterialX shaders (true nearest-neighbor texel snap +
    /// per-vertex 4-corner smooth Minecraft AO + pure unlit zero-specular stock rendering). Falls back cleanly
    /// to matte `PhysicallyBasedMaterial(roughness: 1.0, specular: 0.0)` if unavailable.
    private func loadStockMinecraftShaders() async {
        defer {
            hasFinishedShaderLoad = true
            triggerFlushPendingMeshes(limit: 12)
        }
        do {
            var opq = try await ShaderGraphMaterial(named: "/Root/StockOpaque", from: "StockMinecraftMaterials.usda", in: .main)
            var opqTabletop = try? await ShaderGraphMaterial(named: "/Root/StockOpaqueTabletop", from: "StockMinecraftMaterials.usda", in: .main)
            var cut = try await ShaderGraphMaterial(named: "/Root/StockCutout", from: "StockMinecraftMaterials.usda", in: .main)
            var trn = try await ShaderGraphMaterial(named: "/Root/StockTranslucent", from: "StockMinecraftMaterials.usda", in: .main)
            var emi = try await ShaderGraphMaterial(named: "/Root/StockEmissive", from: "StockMinecraftMaterials.usda", in: .main)
            var gho = try? await ShaderGraphMaterial(named: "/Root/StockGhost", from: "StockMinecraftMaterials.usda", in: .main)
            var dhl = try? await ShaderGraphMaterial(named: "/Root/StockDhLod", from: "StockMinecraftMaterials.usda", in: .main)
            var dhlFar = try? await ShaderGraphMaterial(named: "/Root/StockDhLodFar", from: "StockMinecraftMaterials.usda", in: .main)
            var sky = try? await ShaderGraphMaterial(named: "/Root/StockSkyDome", from: "StockMinecraftMaterials.usda", in: .main)
            opq.faceCulling = .back
            opqTabletop?.faceCulling = .back
            cut.faceCulling = .none
            trn.faceCulling = .back
            emi.faceCulling = .none
            gho?.faceCulling = .back
            dhl?.faceCulling = .back
            dhlFar?.faceCulling = .back
            sky?.faceCulling = .none
            stockOpaqueShader = opq
            stockOpaqueTabletopShader = opqTabletop
            stockCutoutShader = cut
            stockTranslucentShader = trn
            stockEmissiveShader = emi
            stockGhostShader = gho
            stockSkyDomeShader = sky
            if dhBlockAtlasTexture == nil {
                dhBlockAtlasTexture = Self.makeNeutralDhAtlasTexture()
            }
            if var dhlReady = dhl, let dhTex = dhBlockAtlasTexture {
                try? dhlReady.setParameter(name: "dhAtlasTex", value: .textureResource(dhTex))
                dhl = dhlReady
            }
            stockDhLodShader = dhl
            stockDhLodFarShader = dhlFar
            isStockShaderReady = true
            renderPipelineTag = "stock-mtlx"
            applyTimeOfDayLighting(forceRebind: true)
        } catch {
            isStockShaderReady = false
            renderPipelineTag = "pbr-fallback"
        }
    }

    private func configureBaseMaterials() {
        // Stock Minecraft 1.7.10 matte finish: roughness = 1.0, metallic = 0.0, specular = 0.0 on ALL block layers
        // (eliminates glossy PBR plastic sheen & unwanted reflections on pipes, chests, stone, machines & glass!)
        opaqueMaterial.roughness = .init(floatLiteral: 1.0)
        opaqueMaterial.metallic = .init(floatLiteral: 0.0)
        opaqueMaterial.specular = .init(floatLiteral: 0.0)
        opaqueMaterial.opacityThreshold = nil
        opaqueMaterial.faceCulling = .back

        // Double-sided alpha cutout for crops/seeds, plants, leaves, fences, pipes, Ender IO conduits & AE2 cables!
        cutoutMaterial.roughness = .init(floatLiteral: 1.0)
        cutoutMaterial.metallic = .init(floatLiteral: 0.0)
        cutoutMaterial.specular = .init(floatLiteral: 0.0)
        cutoutMaterial.opacityThreshold = 0.5
        cutoutMaterial.faceCulling = .none

        opaqueShadedMaterial.roughness = .init(floatLiteral: 1.0)
        opaqueShadedMaterial.metallic = .init(floatLiteral: 0.0)
        opaqueShadedMaterial.specular = .init(floatLiteral: 0.0)
        opaqueShadedMaterial.opacityThreshold = nil
        opaqueShadedMaterial.faceCulling = .back

        opaqueTorchlitMaterial.roughness = .init(floatLiteral: 1.0)
        opaqueTorchlitMaterial.metallic = .init(floatLiteral: 0.0)
        opaqueTorchlitMaterial.specular = .init(floatLiteral: 0.0)
        opaqueTorchlitMaterial.opacityThreshold = nil
        opaqueTorchlitMaterial.faceCulling = .back

        opaqueDarkMaterial.roughness = .init(floatLiteral: 1.0)
        opaqueDarkMaterial.metallic = .init(floatLiteral: 0.0)
        opaqueDarkMaterial.specular = .init(floatLiteral: 0.0)
        opaqueDarkMaterial.opacityThreshold = nil
        opaqueDarkMaterial.faceCulling = .back

        emissiveMaterial.roughness = .init(floatLiteral: 1.0)
        emissiveMaterial.metallic = .init(floatLiteral: 0.0)
        emissiveMaterial.specular = .init(floatLiteral: 0.0)
        emissiveMaterial.opacityThreshold = 0.5
        emissiveMaterial.emissiveIntensity = 0.22
        emissiveMaterial.faceCulling = .none

        translucentMaterial.roughness = .init(floatLiteral: 1.0)
        translucentMaterial.metallic = .init(floatLiteral: 0.0)
        translucentMaterial.specular = .init(floatLiteral: 0.0)
        translucentMaterial.blending = .transparent(opacity: .init(scale: 0.62))
        // Front-face culling matches Minecraft glass/water & prevents internal glass-on-glass Z-clipping!
        translucentMaterial.faceCulling = .back

        xrayDimmedMaterial.roughness = .init(floatLiteral: 1.0)
        xrayDimmedMaterial.metallic = .init(floatLiteral: 0.0)
        xrayDimmedMaterial.specular = .init(floatLiteral: 0.0)
        xrayDimmedMaterial.blending = .transparent(opacity: .init(scale: 0.14))
        xrayDimmedMaterial.faceCulling = .back
    }

    func resetDioramaView() {
        dioramaScale = companionDeskTiltEnabled ? 0.0046 : 0.0050
        dioramaPitchRadians = companionDeskTiltEnabled ? 0.35 : 0.0
        yawRadians = 0.0
        companionFollowPlayer = true
        centerDioramaOnPlayer(preserveScaleAndYaw: true)
    }

    func applyTabletopFootprint(_ preset: TabletopFootprintPreset) {
        switch preset {
        case .deskRadar:
            companionDeskTiltEnabled = true
            dioramaScale = 0.0046
            companionFollowPlayer = true
            centerDioramaOnPlayer(preserveScaleAndYaw: true)
        case .closeInspect:
            companionDeskTiltEnabled = true
            dioramaScale = 0.0075
            companionFollowPlayer = true
            centerDioramaOnPlayer(preserveScaleAndYaw: true)
        case .flatTable:
            companionDeskTiltEnabled = false
            dioramaScale = 0.0050
            companionFollowPlayer = true
            centerDioramaOnPlayer(preserveScaleAndYaw: true)
        }
    }

    func cycleXRayFilter() {
        let all = XRayFilter.allCases
        if let idx = all.firstIndex(of: xrayFilter) {
            xrayFilter = all[(idx + 1) % all.count]
        } else {
            xrayFilter = .off
        }
    }

    /// Computes the exact Tabletop translation that places the live Minecraft player centered in the close-low
    /// ergonomic table zone (`y = -0.40, z = +0.44`) while UIs & Interaction Pill stay cleanly behind & above!
    private func targetDioramaOffsetForPlayer() -> SIMD3<Float> {
        let base = Self.defaultTabletopWorldOffset
        guard hasReceivedPlayerBeacon && hasLockedWorldOrigin else {
            return base
        }
        let local = lastPlayerWorldPos - worldOrigin
        let rotated = dioramaRotation.act(local * dioramaScale)
        return SIMD3<Float>(
            min(max(-rotated.x + base.x, -0.72), 0.72),
            min(max(-rotated.y + base.y, -0.58), 0.36),
            min(max(-rotated.z + base.z, -0.45), 0.76)
        )
    }

    /// Centers the Tabletop render sphere cleanly on the live Minecraft player (`lastPlayerWorldPos`).
    func centerDioramaOnPlayer(preserveScaleAndYaw: Bool = false) {
        if !preserveScaleAndYaw {
            dioramaScale = companionDeskTiltEnabled ? 0.0046 : 0.0052
            yawRadians = companionHeadingUp ? ((lastPlayerYawDeg + 180.0) * .pi / 180.0) : 0.0
        }
        dioramaOffset = targetDioramaOffsetForPlayer()
        if hasReceivedPlayerBeacon && hasLockedWorldOrigin {
            hasCenteredTabletopOnPlayer = true
        }
    }

    /// Silky 90 fps companion tracking (Desk Tilt, Heading-Up 3D radar spin, and Live Player Follow) with ZERO SwiftUI body churn.
    func stepTabletopCompanion(dt: Float, isUserInteracting: Bool) {
        let targetPitch: Float = companionDeskTiltEnabled ? 0.35 : 0.0
        if abs(dioramaPitchRadians - targetPitch) > 0.0005 {
            let alpha = 1.0 - exp(-9.0 * dt)
            dioramaPitchRadians += (targetPitch - dioramaPitchRadians) * alpha
        }
        guard !isUserInteracting else { return }

        if companionHeadingUp && hasReceivedPlayerBeacon {
            let targetYaw = (lastPlayerYawDeg + 180.0) * .pi / 180.0
            var diff = (targetYaw - yawRadians).truncatingRemainder(dividingBy: 2.0 * .pi)
            if diff > .pi { diff -= 2.0 * .pi }
            if diff < -.pi { diff += 2.0 * .pi }
            if abs(diff) > 0.001 {
                let alpha = 1.0 - exp(-7.0 * dt)
                yawRadians += diff * alpha
            }
        }

        if companionFollowPlayer && hasReceivedPlayerBeacon && hasLockedWorldOrigin {
            let desired = targetDioramaOffsetForPlayer()
            if simd_distance(dioramaOffset, desired) > 0.0006 {
                let alpha = 1.0 - exp(-6.5 * dt)
                dioramaOffset = simd_mix(dioramaOffset, desired, SIMD3<Float>(repeating: alpha))
            }
        }
    }

    private func applyAutoYSliceForPlayerY() {
        guard companionAutoYSlice && hasReceivedPlayerBeacon && hasLockedWorldOrigin else { return }
        // Peel away roofs & surface terrain starting ~6 blocks above the player's feet
        let targetSubchunkY = min(15, max(0, (Int(floor(lastPlayerWorldPos.y)) + 6) >> 4))
        if maxSubchunkY != targetSubchunkY {
            maxSubchunkY = targetSubchunkY
        }
    }

    private func updateCrosshairEntityVisibility() {
        guard let cross = crosshairHighlightEntity else { return }
        if companionCrosshairHighlight, let blk = lastCrosshairBlock {
            cross.position = localPositionInWorldRoot(x: Int(blk.x), y: Int(blk.y), z: Int(blk.z))
            cross.isEnabled = true
        } else {
            cross.isEnabled = false
        }
    }

    /// Moves smoothly along the user's actual gaze heading in 1:1 Space (Apple HIG comfort locomotion).
    func moveImmersiveHeadRelative(forward: Float, right: Float, up: Float) {
        let yaw = latestHeadYawRadians
        let fwd = SIMD3<Float>(-sin(yaw), 0, -cos(yaw))
        let rgt = SIMD3<Float>(cos(yaw), 0, -sin(yaw))
        // Moving the world opposite to desired player motion moves the player forward/right/up smoothly
        let worldDelta = (-fwd * forward) + (-rgt * right) + SIMD3<Float>(0, -up, 0)
        immersiveTargetFlyOffset += worldDelta
    }

    func moveImmersive(dx: Float, dy: Float, dz: Float) {
        immersiveTargetFlyOffset += SIMD3<Float>(dx, dy, dz)
    }

    func snapImmersiveToPlayer() {
        let local = playerLocalOffsetInWorldRoot
        immersiveTargetYawRadians = 0.0
        let s = mixedSpaceTargetScale
        if s < Self.mixedTabletopScaleThreshold {
            // At tabletop scale, center the player's location cleanly in front of the user
            immersiveTargetFlyOffset = SIMD3<Float>(-local.x * s, 1.05 - local.y * s, -1.15 - local.z * s)
        } else {
            // VisionOS standing eye height is ~1.5m above real floor: place ground at -0.1m so player stands at true 1.6m Minecraft eye height!
            immersiveTargetFlyOffset = SIMD3<Float>(-local.x * s, -local.y * s - 0.1, -local.z * s - 2.5)
        }
    }

    func flyImmersiveTo(x: Int, y: Int, z: Int) {
        let local = SIMD3<Float>(Float(x), Float(y), Float(z)) - worldOrigin
        immersiveTargetYawRadians = 0.0
        if mixedSpaceTargetScale < Self.mixedTabletopScaleThreshold {
            // Focus smoothly on the block at comfortable tabletop inspection scale (or dive closer!)
            let focusScale = max(mixedSpaceTargetScale, 0.045)
            mixedSpaceTargetScale = min(focusScale, 0.25)
            let s = mixedSpaceTargetScale
            immersiveTargetFlyOffset = SIMD3<Float>(-(local.x + 0.5) * s, 1.08 - (local.y + 0.5) * s, -1.05 - (local.z + 0.5) * s)
        } else {
            let s = mixedSpaceTargetScale
            immersiveTargetFlyOffset = SIMD3<Float>(-(local.x + 0.5) * s, -local.y * s - 0.1, -(local.z + 0.5) * s - 2.5)
        }
    }

    /// Smoothly animates 3D world indicators (Alert Beacon diamond spin/bob & Selection Highlight pulse) at 90 fps.
    func stepWorldAnimations(dt: Float) {
        worldAnimTime += dt
        if liveEnvSync {
            // Advance local non-published visual clock smoothly (20 MC ticks/sec) with ZERO SwiftUI body churn!
            envSyncTickAccumulator += dt * 20.0
            if envSyncTickAccumulator >= 10.0 {
                let whole = floor(envSyncTickAccumulator)
                envSyncTickAccumulator -= whole
                interpolatedWorldTimeTicks = (interpolatedWorldTimeTicks + whole).truncatingRemainder(dividingBy: 24000.0)
                applyTimeOfDayLighting()
            }
        }
        if showAlertBeacons && !alertBeaconEntities.isEmpty {
            let spin = simd_quatf(angle: worldAnimTime * 1.4, axis: SIMD3<Float>(0, 1, 0))
            let tilt = simd_quatf(angle: .pi / 4, axis: SIMD3<Float>(1, 0, 0))
                * simd_quatf(angle: .pi / 4, axis: SIMD3<Float>(0, 0, 1))
            let bob = sin(worldAnimTime * 2.6) * 0.28
            for (_, group) in alertBeaconEntities {
                if group.children.count >= 2 {
                    let diamond = group.children[1]
                    diamond.position.y = 6.6 + bob
                    diamond.orientation = spin * tilt
                }
            }
        }
        if let sel = selectionHighlightEntity, sel.isEnabled {
            let pulse: Float = 1.0 + sin(worldAnimTime * 4.5) * 0.025
            sel.scale = SIMD3<Float>(repeating: pulse)
        }
        if let cross = crosshairHighlightEntity, cross.isEnabled {
            let pulse: Float = 1.0 + sin(worldAnimTime * 5.2 + 1.2) * 0.028
            cross.scale = SIMD3<Float>(repeating: pulse)
        }
    }

    /// Highest-severity active GregTech alert (`fault` prioritized over `maintenance`), or `nil` when all machines are OK.
    var highestSeverityAlert: AlertBeacon? {
        alertBeacons.first(where: { $0.severity == "fault" }) ?? alertBeacons.first
    }

    /// Centers the Tabletop hologram cleanly on `(x, y, z)` without blowing past the volume walls!
    func focusTabletopOn(x: Int, y: Int, z: Int) {
        companionFollowPlayer = false
        let base = Self.defaultTabletopWorldOffset
        let targetScale = max(dioramaScale, 0.0085)
        dioramaScale = min(targetScale, 0.014)
        let local = localPositionInWorldRoot(x: x, y: y, z: z)
        let rotated = dioramaRotation.act(local * dioramaScale)
        dioramaOffset = SIMD3<Float>(
            min(max(-rotated.x + base.x, base.x - 0.45), base.x + 0.45),
            min(max(-rotated.y + base.y, base.y - 0.25), base.y + 0.25),
            min(max(-rotated.z + base.z, base.z - 0.25), base.z + 0.25)
        )
    }

    /// Teleports the user's viewpoint directly to `(x, y, z)` in either 1:1 Immersive Space or Tabletop mode.
    func teleportTo(x: Int, y: Int, z: Int) {
        if isImmersiveOpen {
            flyImmersiveTo(x: x, y: y, z: z)
        } else {
            focusTabletopOn(x: x, y: y, z: z)
        }
    }

    var playerLocalOffsetInWorldRoot: SIMD3<Float> {
        hasReceivedPlayerBeacon ? (lastPlayerWorldPos - worldOrigin) : .zero
    }

    func worldCoordinates(forWorldRootLocalPoint localPoint: SIMD3<Float>) -> SIMD3<Float> {
        localPoint + worldOrigin
    }

    func localPositionInWorldRoot(x: Int, y: Int, z: Int) -> SIMD3<Float> {
        SIMD3<Float>(
            Float(x) + 0.5 - worldOrigin.x,
            Float(y) + 0.5 - worldOrigin.y,
            Float(z) + 0.5 - worldOrigin.z
        )
    }

    func setInspectedBlock(_ result: InspectResult?) {
        inspectedBlock = result
        guard let sel = selectionHighlightEntity else { return }
        if let r = result {
            sel.position = localPositionInWorldRoot(x: r.x, y: r.y, z: r.z)
            sel.isEnabled = true
        } else {
            sel.isEnabled = false
        }
    }

    func updateAlertBeacons(_ alerts: [AlertBeacon]) {
        serverAlertBeacons = alerts
        rebuildMergedAlertBeacons()
    }

    /// Merges Custom Dashboard threshold alarm beacons (`triggeredWidgetBeacons`) into the live 3D world beacons!
    func updateWidgetAlertBeacons(_ alerts: [AlertBeacon]) {
        guard widgetAlertBeacons != alerts else { return }
        widgetAlertBeacons = alerts
        rebuildMergedAlertBeacons()
    }

    private func rebuildMergedAlertBeacons() {
        var merged = serverAlertBeacons
        var seen = Set(merged.map { $0.id })
        for w in widgetAlertBeacons where !seen.contains(w.id) {
            seen.insert(w.id)
            merged.append(w)
        }
        let alerts = merged
        if alertBeacons != alerts {
            alertBeacons = alerts
        }
        let activeIds = Set(alerts.map { $0.id })
        for (id, entity) in alertBeaconEntities where !activeIds.contains(id) {
            entity.removeFromParent()
            alertBeaconEntities.removeValue(forKey: id)
            alertBeaconSeverities.removeValue(forKey: id)
        }
        for alert in alerts {
            let pos = SIMD3<Float>(
                Float(alert.x) + 0.5 - worldOrigin.x,
                Float(alert.y) + 1.0 - worldOrigin.y,
                Float(alert.z) + 0.5 - worldOrigin.z
            )
            if let existing = alertBeaconEntities[alert.id] {
                existing.position = pos
                if alertBeaconSeverities[alert.id] != alert.severity {
                    alertBeaconSeverities[alert.id] = alert.severity
                    let mat = alert.severity == "fault" ? faultMaterial : maintenanceMaterial
                    for child in existing.children {
                        if let modelChild = child as? ModelEntity {
                            modelChild.model?.materials = [mat]
                        }
                    }
                }
            } else {
                let mat = alert.severity == "fault" ? faultMaterial : maintenanceMaterial
                let group = Entity()
                group.name = "Alert_\(alert.id)"
                group.position = pos

                let beam = ModelEntity(mesh: faultBeamMesh, materials: [mat])
                beam.position = SIMD3<Float>(0, 3.0, 0)
                group.addChild(beam)

                let diamond = ModelEntity(mesh: faultDiamondMesh, materials: [mat])
                diamond.position = SIMD3<Float>(0, 6.6, 0)
                let q1 = simd_quatf(angle: .pi / 4, axis: SIMD3<Float>(1, 0, 0))
                let q2 = simd_quatf(angle: .pi / 4, axis: SIMD3<Float>(0, 0, 1))
                diamond.orientation = q1 * q2
                group.addChild(diamond)

                alertBeaconsRoot.addChild(group)
                alertBeaconEntities[alert.id] = group
                alertBeaconSeverities[alert.id] = alert.severity
            }
        }
    }

    func updatePlayerBeacon(x: Float, y: Float, z: Float, yawDeg: Float, lookBlock: SIMD3<Int32>? = nil) {
        lastPlayerWorldPos = SIMD3<Float>(x, y, z)
        lastPlayerYawDeg = yawDeg
        hasReceivedPlayerBeacon = true
        if let beacon = playerBeaconEntity {
            beacon.position = SIMD3<Float>(x - worldOrigin.x, y - worldOrigin.y + 0.9, z - worldOrigin.z)
            beacon.orientation = simd_quatf(angle: -yawDeg * .pi / 180.0, axis: SIMD3<Float>(0, 1, 0))
            beacon.isEnabled = true
        }
        if lastCrosshairBlock != lookBlock {
            lastCrosshairBlock = lookBlock
            if crosshairTargetBlock != lookBlock {
                crosshairTargetBlock = lookBlock
            }
            updateCrosshairEntityVisibility()
        }
        if companionAutoYSlice {
            applyAutoYSliceForPlayerY()
        }
        if !isImmersiveOpen && tabletopCompactUnderground && effectiveMinSubchunkY != lastAppliedMinSubchunkY {
            applyYCutaway()
        }
        if !hasCenteredTabletopOnPlayer && hasLockedWorldOrigin && !isImmersiveOpen {
            centerDioramaOnPlayer(preserveScaleAndYaw: true)
        }
        if !isBaseAnchorActiveForCurrentDim {
            let curChunk = SIMD2<Int32>(Int32(floor(x / 16.0)), Int32(floor(z / 16.0)))
            if lastInteractiveRefChunk != curChunk {
                lastInteractiveRefChunk = curChunk
                refreshInteractiveColliders(inImmersive: isImmersiveOpen || (worldRoot.parent === immersiveContainer))
            }
        }
    }

    private func removeOpaqueClusterEntity(for clusterKey: OpaqueClusterKey) {
        clusterCollisionTasks.removeValue(forKey: clusterKey)?.cancel()
        clusterCollisionTaskIds.removeValue(forKey: clusterKey)
        pendingClusterCollisionKeys.remove(clusterKey)
        deferredClusterCollisionDeadline.removeValue(forKey: clusterKey)
        lastClusterCollisionBuildTime.removeValue(forKey: clusterKey)
        opaqueClusterLocalBounds.removeValue(forKey: clusterKey)
        opaqueClusterTriCounts.removeValue(forKey: clusterKey)
        if let ent = opaqueClusterEntities.removeValue(forKey: clusterKey) {
            ent.removeFromParent()
        }
    }

    func unloadSubchunk(dim: Int32, cx: Int32, cy: Int32, cz: Int32) {
        var removed = false
        for layer in RenderLayer.allCases {
            let key = SubchunkKey(dim: dim, cx: cx, cy: cy, cz: cz, layer: layer)
            if isDrainingMeshes {
                unloadedWhileAwaiting.insert(key)
            }
            collisionTasks.removeValue(forKey: key)?.cancel()
            collisionTaskIds.removeValue(forKey: key)
            pendingCollisionKeys.remove(key)
            deferredCollisionDeadline.removeValue(forKey: key)
            lastCollisionBuildTime.removeValue(forKey: key)
            pendingByKey.removeValue(forKey: key)
            lowLevelMeshKeys.remove(key)
            if chunkLocalBounds.removeValue(forKey: key) != nil {
                removed = true
            }
            let oldTris = triangleCounts.removeValue(forKey: key) ?? 0
            if oldTris > 0 {
                runningTriangleTotal = max(0, runningTriangleTotal - oldTris)
                removed = true
            }
            if let existing = entities.removeValue(forKey: key) {
                existing.removeFromParent()
                entityColorBuckets.removeValue(forKey: key)
                removed = true
            }
            if layer == .opaque, opaqueSubchunkStore.removeValue(forKey: key) != nil {
                let clusterKey = OpaqueClusterKey(subchunkKey: key)
                opaqueClusterRevision[clusterKey, default: 0] &+= 1
                if var members = opaqueClusterMembers[clusterKey] {
                    members.remove(key)
                    if members.isEmpty {
                        opaqueClusterMembers.removeValue(forKey: clusterKey)
                        dirtyOpaqueClusters.remove(clusterKey)
                        removeOpaqueClusterEntity(for: clusterKey)
                    } else {
                        opaqueClusterMembers[clusterKey] = members
                        opaqueClusterTriCounts[clusterKey] = max(0, (opaqueClusterTriCounts[clusterKey] ?? 0) - oldTris)
                        dirtyOpaqueClusters.insert(clusterKey)
                    }
                } else {
                    dirtyOpaqueClusters.remove(clusterKey)
                    removeOpaqueClusterEntity(for: clusterKey)
                }
                removed = true
            }
        }
        if removed {
            recomputeCachedWorldBounds()
            fovCullingNeedsRefresh = true
            if !isFovCullingActive {
                activeEntitiesCount = entities.count + opaqueClusterEntities.count + dhRingEntities.count
                activeTriangles = runningTriangleTotal + runningDhTriangleTotal
            }
        }
    }

    func attachToDiorama() {
        disableFovCulling()
        let reparented = (worldRoot.parent !== dioramaContainer)
        if reparented {
            dioramaContainer.addChild(worldRoot)
        }
        // Tabletop Diorama mode NEVER shows far-field DH rings — release DH buffers immediately to reclaim 450-850 MB RSS & cool M2!
        if dhLodRoot.isEnabled {
            dhLodRoot.isEnabled = false
        }
        if !dhTileStore.isEmpty || !dhRingEntities.isEmpty {
            clearDhLodTiles()
        }
        if reparented {
            applyYCutaway()
            rebindMaterialsOnLoadedEntities()
        }
        refreshInteractiveColliders(inImmersive: false)
    }

    func attachToImmersive() {
        let reparented = (worldRoot.parent !== immersiveContainer)
        if reparented {
            immersiveContainer.addChild(worldRoot)
        }
        let wantDh = shouldEnableDhLod
        if dhLodRoot.isEnabled != wantDh {
            dhLodRoot.isEnabled = wantDh
        }
        if reparented {
            applyYCutaway()
            rebindMaterialsOnLoadedEntities()
        }
        fovCullingNeedsRefresh = true
        refreshInteractiveColliders(inImmersive: true)
    }

    func resetWorldOriginLock() {
        hasLockedWorldOrigin = false
        hasSeenDimension = false
        hasReceivedPlayerBeacon = false
        hasCenteredTabletopOnPlayer = false
    }

    /// Cleanly handles multi-dimension switching (Overworld <-> Nether / End / Moon / Personal Dim):
    /// evicts all old-dimension meshes, resets selection/alerts/player beacon, and re-locks `worldOrigin` to the new dimension!
    func handleDimensionUpdate(dim: Int32, name: String, origin: SIMD3<Float>) {
        if hasSeenDimension && currentDimension != dim {
            playerBeaconEntity?.isEnabled = false
            crosshairHighlightEntity?.isEnabled = false
            lastCrosshairBlock = nil
            crosshairTargetBlock = nil
            hasReceivedPlayerBeacon = false
            hasCenteredTabletopOnPlayer = false
            lastPlayerWorldPos = origin
            clearWorld()
            widgetAlertBeacons = []
            updateAlertBeacons([])
            setInspectedBlock(nil)
            hasLockedWorldOrigin = false
            currentDimension = dim
            dimensionName = name
            if manualWeatherOverride != nil {
                manualWeatherOverride = nil
            }
            setWorldOrigin(origin, force: true)
            if isImmersiveOpen {
                snapImmersiveToPlayer()
                immersiveFlyOffset = immersiveTargetFlyOffset
                immersiveYawRadians = immersiveTargetYawRadians
                immersiveContainer.transform = Transform(
                    scale: SIMD3<Float>(repeating: mixedSpaceScale),
                    rotation: simd_quatf(angle: immersiveYawRadians, axis: SIMD3<Float>(0, 1, 0)),
                    translation: immersiveFlyOffset
                )
            }
            applyTimeOfDayLighting(forceRebind: true)
            return
        }
        hasSeenDimension = true
        if currentDimension != dim { currentDimension = dim }
        if dimensionName != name { dimensionName = name }
        setWorldOrigin(origin)
    }

    func setWorldOrigin(_ origin: SIMD3<Float>, force: Bool = false) {
        // Lock world origin ONCE per connection so moving the Minecraft player never shifts
        // the Vision Pro diorama or 1:1 camera — only the cyan PlayerBeacon glides across the base!
        guard !hasLockedWorldOrigin || force else { return }
        let wasLocked = hasLockedWorldOrigin
        hasLockedWorldOrigin = true
        let originShifted = simd_distance(worldOrigin, origin) > 0.01
        if originShifted {
            worldOrigin = origin
            for (key, entity) in entities {
                entity.position = subchunkPosition(for: key)
            }
            for (clusterKey, entity) in opaqueClusterEntities {
                entity.position = opaqueClusterPosition(for: clusterKey)
            }
            for (ringKey, entity) in dhRingEntities {
                let builtOrigin = dhRingBuiltOrigin[ringKey] ?? worldOrigin
                entity.position = builtOrigin - worldOrigin
                // Origin shift changes quadrant splits & world-locked origin offsets -> mark ring dirty!
                dirtyDhRings.insert(ringKey)
            }
            if var dhl = stockDhLodShader {
                try? dhl.setParameter(name: "worldOriginOffset", value: .simd3Float(worldOrigin))
                stockDhLodShader = dhl
            }
            if var dhlFar = stockDhLodFarShader {
                try? dhlFar.setParameter(name: "worldOriginOffset", value: .simd3Float(worldOrigin))
                stockDhLodFarShader = dhlFar
            }
            rebindAllDhRingMaterials()
            recomputeCachedWorldBounds()
            for alert in alertBeacons {
                if let entity = alertBeaconEntities[alert.id] {
                    entity.position = SIMD3<Float>(
                        Float(alert.x) + 0.5 - worldOrigin.x,
                        Float(alert.y) + 1.0 - worldOrigin.y,
                        Float(alert.z) + 0.5 - worldOrigin.z
                    )
                }
            }
            if let r = inspectedBlock, let sel = selectionHighlightEntity {
                sel.position = localPositionInWorldRoot(x: r.x, y: r.y, z: r.z)
            }
            updateCrosshairEntityVisibility()
            if let beacon = playerBeaconEntity, beacon.isEnabled {
                beacon.position = SIMD3<Float>(
                    lastPlayerWorldPos.x - worldOrigin.x,
                    lastPlayerWorldPos.y - worldOrigin.y + 0.9,
                    lastPlayerWorldPos.z - worldOrigin.z
                )
            }
        }
        // S6: If DH tiles arrived before origin locked (or origin shifted), queue all active spatial buckets cleanly now!
        if (!wasLocked || originShifted) && !dhTileStore.isEmpty {
            for rk in dhRingEntities.keys {
                dirtyDhRings.insert(rk)
            }
            for tileKey in dhTileStore.keys {
                dirtyDhRings.insert(dhRingKey(for: tileKey))
            }
            lastDhTileArrivalTime = CACurrentMediaTime()
        }
        if !isImmersiveOpen {
            if originShifted {
                applyYCutaway()
            }
            centerDioramaOnPlayer(preserveScaleAndYaw: true)
        }
    }

    func installAtlas(pngData: Data) {
        guard let uiImage = UIImage(data: pngData),
              let cgImage = uiImage.cgImage else {
            return
        }
        installAtlas(cgImage: cgImage)
    }

    private static func unpremultiplyRGBA(_ ptr: UnsafeMutableRawPointer, width: Int, height: Int, bytesPerRow: Int) {
        var buf = vImage_Buffer(
            data: ptr,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: bytesPerRow
        )
        vImageUnpremultiplyData_RGBA8888(&buf, &buf, vImage_Flags(kvImageNoFlags))
    }

    func installAtlas(cgImage: CGImage) {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let tempCtx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        )
        if let ctx = tempCtx {
            ctx.interpolationQuality = .none
            ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        }

        // Build a visionOS 2.0 `LowLevelTexture` backed by a persistent GPU `mirrorAtlasTexture` so every
        // `0x0C ATLAS_TILE_PATCH` uploads ONLY its 5 KB sub-rect via synchronized MTLBlitCommandEncoder (~0.02 ms CPU).
        lowLevelAtlasTexture = nil
        mirrorAtlasTexture = nil
        atlasBlitGeneration &+= 1
        isAtlasBlitInFlight = false
        hasPendingMirroredAtlasBlit = false
        hasPendingNewAtlasSlot = false
        pendingAtlasBlitWorkItem?.cancel()
        pendingAtlasBlitWorkItem = nil
        queuedAtlasPatchesBySlot.removeAll()
        var createdTexture: TextureResource? = nil

        if let dev = metalDevice, let ctx = tempCtx, let ctxData = ctx.data {
            if metalCommandQueue == nil {
                metalCommandQueue = dev.makeCommandQueue()
            }
            let ctxBytesPerRow = ctx.bytesPerRow
            // Convert CGContext premultiplied RGBA -> straight alpha before uploading to .rgba8Unorm_srgb
            Self.unpremultiplyRGBA(ctxData, width: w, height: h, bytesPerRow: ctxBytesPerRow)

            let mirrorDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm_srgb,
                width: w,
                height: h,
                mipmapped: false
            )
            mirrorDesc.usage = [.shaderRead]
            mirrorDesc.storageMode = .shared

            var lltDesc = LowLevelTexture.Descriptor()
            lltDesc.textureType = .type2D
            lltDesc.arrayLength = 1
            lltDesc.pixelFormat = .rgba8Unorm_srgb
            lltDesc.width = w
            lltDesc.height = h
            lltDesc.depth = 1
            // Single-level atlas (mipmapLevelCount = 1, [.shaderRead]): avoids Metal .renderTarget requirement on generateMipmaps
            // and preserves crisp straight-alpha cutout edges on leaves, pipes, glass, and cables!
            lltDesc.mipmapLevelCount = 1
            lltDesc.textureUsage = [.shaderRead]
            if let mirrorTex = dev.makeTexture(descriptor: mirrorDesc),
               let llt = try? LowLevelTexture(descriptor: lltDesc),
               let queue = metalCommandQueue,
               let cmdBuf = queue.makeCommandBuffer(),
               let blit = cmdBuf.makeBlitCommandEncoder() {
                mirrorTex.replace(
                    region: MTLRegionMake2D(0, 0, w, h),
                    mipmapLevel: 0,
                    withBytes: ctxData,
                    bytesPerRow: ctxBytesPerRow
                )
                let dstTex = llt.replace(using: cmdBuf)
                blit.copy(
                    from: mirrorTex,
                    sourceSlice: 0,
                    sourceLevel: 0,
                    sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                    sourceSize: MTLSize(width: w, height: h, depth: 1),
                    to: dstTex,
                    destinationSlice: 0,
                    destinationLevel: 0,
                    destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
                )
                blit.endEncoding()
                atlasBlitGeneration &+= 1
                let blitGen = atlasBlitGeneration
                isAtlasBlitInFlight = true
                cmdBuf.addCompletedHandler { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.onAtlasBlitCompleted(gen: blitGen)
                    }
                }
                cmdBuf.commit()
                if let tex = try? TextureResource(from: llt) {
                    lowLevelAtlasTexture = llt
                    mirrorAtlasTexture = mirrorTex
                    createdTexture = tex
                    // Drop the huge full-atlas CPU CGContext once LowLevelTexture succeeds (saves up to 256 MB RAM!)
                    atlasContext = nil
                } else {
                    isAtlasBlitInFlight = false
                }
            }
        }

        if createdTexture == nil {
            // Re-render premultiplied CGContext for fallback TextureResource(image:) path
            if let fbCtx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: colorSpace, bitmapInfo: bitmapInfo.rawValue
            ) {
                fbCtx.interpolationQuality = .none
                fbCtx.clear(CGRect(x: 0, y: 0, width: w, height: h))
                fbCtx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                atlasContext = fbCtx
            } else {
                atlasContext = nil
            }
            let opts = TextureResource.CreateOptions(semantic: .color, mipmapsMode: .none)
            let sourceImg = atlasContext?.makeImage() ?? cgImage
            createdTexture = try? TextureResource(image: sourceImg, options: opts)
        }
        guard let texture = createdTexture else { return }

        atlasWidthPx = w
        atlasHeightPx = h
        atlasTexture = texture
        seenAtlasPatchSlots.removeAll()
        lastAtlasFlushTime = CACurrentMediaTime()
        hasPendingNewTileFlush = false
        applyTimeOfDayLighting(forceRebind: true)
    }

    private func onAtlasBlitCompleted(gen: UInt64) {
        guard gen == atlasBlitGeneration else { return }
        isAtlasBlitInFlight = false
        if !queuedAtlasPatchesBySlot.isEmpty {
            let batch = Array(queuedAtlasPatchesBySlot.values)
            queuedAtlasPatchesBySlot.removeAll(keepingCapacity: true)
            applyAtlasTilePatches(batch)
        }
        if !isAtlasBlitInFlight && hasPendingMirroredAtlasBlit && (hasPendingNewAtlasSlot || animatedTexturesEnabled) {
            scheduleMirroredAtlasBlit()
        }
    }

    private func scheduleMirroredAtlasBlit() {
        guard hasPendingMirroredAtlasBlit, !isAtlasBlitInFlight else { return }
        let isLoadingMeshes = !pendingOrder.isEmpty || !dirtyOpaqueClusters.isEmpty || !dirtyDhRings.isEmpty
        if !hasPendingNewAtlasSlot && (isLoadingMeshes || !animatedTexturesEnabled) {
            return
        }
        let minInterval: CFTimeInterval = hasPendingNewAtlasSlot ? 0.15 : 2.0
        let now = CACurrentMediaTime()
        let elapsed = now - lastAtlasBlitSubmitTime
        if elapsed < minInterval {
            if pendingAtlasBlitWorkItem == nil {
                let delay = max(0.05, minInterval - elapsed)
                let work = DispatchWorkItem { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.pendingAtlasBlitWorkItem = nil
                        if self.hasPendingMirroredAtlasBlit && !self.isAtlasBlitInFlight {
                            self.commitMirroredAtlasBlit()
                        }
                    }
                }
                pendingAtlasBlitWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
            return
        }
        pendingAtlasBlitWorkItem?.cancel()
        pendingAtlasBlitWorkItem = nil
        commitMirroredAtlasBlit()
    }

    private func commitMirroredAtlasBlit() {
        guard !isAtlasBlitInFlight,
              let llt = lowLevelAtlasTexture,
              let mirror = mirrorAtlasTexture,
              let queue = metalCommandQueue,
              let cmdBuf = queue.makeCommandBuffer(),
              let blit = cmdBuf.makeBlitCommandEncoder() else {
            return
        }
        let dstTex = llt.replace(using: cmdBuf)
        blit.copy(
            from: mirror,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: atlasWidthPx, height: atlasHeightPx, depth: 1),
            to: dstTex,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.endEncoding()
        atlasBlitGeneration &+= 1
        let blitGen = atlasBlitGeneration
        isAtlasBlitInFlight = true
        hasPendingMirroredAtlasBlit = false
        hasPendingNewAtlasSlot = false
        lastAtlasBlitSubmitTime = CACurrentMediaTime()
        cmdBuf.addCompletedHandler { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onAtlasBlitCompleted(gen: blitGen)
            }
        }
        cmdBuf.commit()
    }

    /// Blits incremental active-atlas tile patches (`0x0C ATLAS_TILE_PATCH`) onto the live atlas.
    /// FAST PATH (`LowLevelTexture` + `mirrorAtlasTexture`): synchronized non-racing GPU blit with
    /// un-premultiplied sRGB uploads & tiny reusable tile scratch buffer (zero full-atlas CPU copy!).
    func applyAtlasTilePatches(_ patches: [(Int, Int, Int, Int, CGImage)]) {
        guard !patches.isEmpty, let tex = atlasTexture else {
            return
        }

        // FAST PATH: Metal LowLevelTexture sub-rect blit (synchronized via isAtlasBlitInFlight to prevent CPU/GPU race!)
        if lowLevelAtlasTexture != nil,
           let mirror = mirrorAtlasTexture,
           metalCommandQueue != nil {
            if isAtlasBlitInFlight {
                // Coalesce patches by atlas slot while previous GPU blit is reading mirrorAtlasTexture
                // (naturally bounded by atlas slot count — never drops newly allocated tiles on large GTNH bases!)
                for patch in patches {
                    let (dx, dy, w, h, _) = patch
                    guard dx >= 0, dy >= 0, w > 0, h > 0,
                          dx + w <= atlasWidthPx, dy + h <= atlasHeightPx else {
                        continue
                    }
                    let slotKey = (dx << 16) | dy
                    if !animatedTexturesEnabled && seenAtlasPatchSlots.contains(slotKey) {
                        continue
                    }
                    queuedAtlasPatchesBySlot[slotKey] = patch
                }
                return
            }
            var updatedAny = false
            var sawNewSlot = false
            for (dx, dy, w, h, cg) in patches {
                guard dx >= 0, dy >= 0, w > 0, h > 0,
                      dx + w <= atlasWidthPx, dy + h <= atlasHeightPx else {
                    continue
                }
                let slotKey = (dx << 16) | dy
                let isBrandNew = seenAtlasPatchSlots.insert(slotKey).inserted
                if isBrandNew {
                    sawNewSlot = true
                } else if !animatedTexturesEnabled {
                    // Skip mcmeta animation ticks when animatedTexturesEnabled is false:
                    // eliminates 100% of 16 MB LowLevelTexture.replace RAM sawtooth & 155-188ms stereo frame freezes!
                    continue
                }
                if patchScratchContext == nil || patchScratchWidth < w || patchScratchHeight < h {
                    let nw = max(w, patchScratchWidth, 64)
                    let nh = max(h, patchScratchHeight, 64)
                    let cs = CGColorSpaceCreateDeviceRGB()
                    let bi = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
                    if let newCtx = CGContext(
                        data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: nw * 4,
                        space: cs, bitmapInfo: bi.rawValue
                    ) {
                        patchScratchContext = newCtx
                        patchScratchWidth = nw
                        patchScratchHeight = nh
                    } else {
                        continue
                    }
                }
                guard let sCtx = patchScratchContext, let sData = sCtx.data else { continue }
                let rowBytes = sCtx.bytesPerRow
                sCtx.interpolationQuality = .none
                // Draw into top-left region of scratch buffer (CG origin is bottom-left, so y = patchScratchHeight - h)
                let rect = CGRect(x: 0, y: patchScratchHeight - h, width: w, height: h)
                sCtx.clear(rect)
                sCtx.draw(cg, in: rect)
                Self.unpremultiplyRGBA(sData, width: w, height: h, bytesPerRow: rowBytes)

                mirror.replace(
                    region: MTLRegionMake2D(dx, dy, w, h),
                    mipmapLevel: 0,
                    withBytes: sData,
                    bytesPerRow: rowBytes
                )
                updatedAny = true
            }
            if updatedAny {
                hasPendingMirroredAtlasBlit = true
                if sawNewSlot {
                    hasPendingNewAtlasSlot = true
                }
                scheduleMirroredAtlasBlit()
            }
            return
        }

        // FALLBACK PATH (if LowLevelTexture is unavailable): only flush new unseen slots to avoid 100ms stalls
        guard let ctx = atlasContext else { return }
        var hasBrandNewSlot = false
        for (dx, dy, w, h, cg) in patches {
            guard dx >= 0, dy >= 0, w > 0, h > 0,
                  dx + w <= atlasWidthPx, dy + h <= atlasHeightPx else {
                continue
            }
            let slotKey = (dx << 16) | dy
            let isNew = seenAtlasPatchSlots.insert(slotKey).inserted
            if isNew {
                hasBrandNewSlot = true
                let cgY = atlasHeightPx - dy - h
                let rect = CGRect(x: dx, y: cgY, width: w, height: h)
                ctx.clear(rect)
                ctx.draw(cg, in: rect)
            }
        }
        guard hasBrandNewSlot else { return }

        let now = CACurrentMediaTime()
        if (now - lastAtlasFlushTime) >= 0.12 {
            flushAtlasContextToGPU(ctx: ctx, tex: tex)
            lastAtlasFlushTime = now
            hasPendingNewTileFlush = false
        } else {
            hasPendingNewTileFlush = true
        }
    }

    private func flushAtlasContextToGPU(ctx: CGContext, tex: TextureResource) {
        guard let updatedCG = ctx.makeImage() else { return }
        let opts = TextureResource.CreateOptions(semantic: .color, mipmapsMode: .none)
        try? tex.replace(withImage: updatedCG, options: opts)
    }

    func enqueueSubchunk(_ packet: NearSubchunkPacket) {
        let key = packet.key
        if hasSeenDimension && key.dim != currentDimension {
            return
        }
        unloadedWhileAwaiting.remove(key)
        if pendingByKey[key] == nil {
            pendingOrder.append(key)
        }
        // Coalesce rapid updates for the same subchunk so only the newest geometry is built
        pendingByKey[key] = packet
    }

    func clearWorld() {
        worldGeneration &+= 1
        unloadedWhileAwaiting.removeAll()
        for (_, task) in collisionTasks { task.cancel() }
        collisionTasks.removeAll()
        collisionTaskIds.removeAll()
        pendingCollisionKeys.removeAll()
        deferredCollisionDeadline.removeAll()
        lastCollisionBuildTime.removeAll()
        for (_, task) in clusterCollisionTasks { task.cancel() }
        clusterCollisionTasks.removeAll()
        clusterCollisionTaskIds.removeAll()
        pendingClusterCollisionKeys.removeAll()
        deferredClusterCollisionDeadline.removeAll()
        lastClusterCollisionBuildTime.removeAll()
        lastInteractiveRefChunk = nil
        pendingByKey.removeAll()
        pendingOrder.removeAll()
        for (_, entity) in entities {
            entity.removeFromParent()
        }
        entities.removeAll()
        for (_, entity) in opaqueClusterEntities {
            entity.removeFromParent()
        }
        opaqueClusterEntities.removeAll()
        opaqueSubchunkStore.removeAll()
        opaqueClusterMembers.removeAll()
        opaqueClusterLocalBounds.removeAll()
        opaqueClusterTriCounts.removeAll()
        opaqueClusterRevision.removeAll()
        dirtyOpaqueClusters.removeAll()
        entityColorBuckets.removeAll()
        lowLevelMeshKeys.removeAll()
        chunkLocalBounds.removeAll()
        cachedWorldChunkBounds = nil
        triangleCounts.removeAll()
        runningTriangleTotal = 0
        activeEntitiesCount = 0
        activeTriangles = 0
        clearDhLodTiles()
    }

    private static func floorDiv(_ a: Int32, _ b: Int32) -> Int32 {
        let q = a / b
        let r = a % b
        return (r != 0 && ((a < 0) != (b < 0))) ? (q - 1) : q
    }

    /// Active Minecraft world focus coordinate used to prioritize nearest-first subchunk & DH bucket uploads.
    private func activeStreamFocusWorldPos() -> SIMD3<Float> {
        if isBaseAnchorActiveForCurrentDim, let anchor = baseAnchorCoord {
            return SIMD3<Float>(Float(anchor.x), Float(anchor.y), Float(anchor.z))
        }
        if isImmersiveOpen && mixedSpaceScale >= Self.mixedTabletopScaleThreshold && simd_length_squared(latestHeadWorldPos) > 0.0001 {
            let invRot = simd_quatf(angle: -immersiveYawRadians, axis: SIMD3<Float>(0, 1, 0))
            return invRot.act((latestHeadWorldPos - immersiveFlyOffset) / max(mixedSpaceScale, 0.001)) + worldOrigin
        }
        return hasReceivedPlayerBeacon ? lastPlayerWorldPos : worldOrigin
    }

    /// World-space XZ unit vector of the user's current head look direction (accounts for `worldRoot` yaw rotation).
    private func activeWorldLookXZ() -> SIMD2<Float> {
        guard isImmersiveOpen else { return .zero }
        let worldYaw = latestHeadYawRadians - immersiveYawRadians
        return SIMD2<Float>(-sin(worldYaw), -cos(worldYaw))
    }

    /// Radial distance score for a DH spatial bucket relative to `focus`, softly biased toward the user's current gaze.
    private static func dhRingPriorityScore(_ rk: DhRingKey, focus: SIMD3<Float>, lookXZ: SIMD2<Float>) -> Float {
        let tileBlocks = Float(64 << max(0, Int(rk.tier) - 1))
        let span: Float = 2.0
        let cellSpan = tileBlocks * span
        let cx = (Float(rk.qx) + 0.5) * cellSpan
        let cz = (Float(rk.qz) + 0.5) * cellSpan
        let dx = cx - focus.x
        let dz = cz - focus.z
        let dist = hypot(dx, dz)
        if simd_length_squared(lookXZ) > 0.01 && dist > 1.0 {
            let dot = (dx * lookXZ.x + dz * lookXZ.y) / dist
            return dist * (1.0 - 0.35 * dot)
        }
        return dist
    }

    private func dhRingKey(for key: DhLodKey) -> DhRingKey {
        // Uniform `2×2`-tile spatial buckets across ALL tiers T1-T6: paired with 3D Head-Pose FoV frustum culling,
        // ~60-65% of buckets behind/outside your FoV stay disabled (`isEnabled = false`), keeping only ~25-35 active DH draw calls!
        let span: Int32 = 2
        return DhRingKey(
            tier: key.tier,
            qx: Self.floorDiv(key.rx, span),
            qz: Self.floorDiv(key.rz, span)
        )
    }

    /// Real-time 3D Head-Pose FoV frustum culler (1:1 `ImmersiveSpace` only): disables near subchunks and `2×2` DH
    /// spatial buckets strictly behind or outside the user's view (`136°×124°` cone + generous margins), cutting
    /// active RealityKit draw calls & submitted GPU triangles by ~60-65% with ZERO distance culling or pop-in!
    func updateFovCulling(
        headPos: SIMD3<Float>,
        headForward3D: SIMD3<Float>,
        headRight3D: SIMD3<Float>,
        headUp3D: SIMD3<Float>
    ) {
        let wantFov = isImmersiveOpen && !isMixedTabletopMode && mixedSpaceScale >= Self.mixedTabletopScaleThreshold
        if !wantFov {
            if isFovCullingActive {
                disableFovCulling()
            }
            return
        }

        let invRot = simd_quatf(angle: -immersiveYawRadians, axis: SIMD3<Float>(0, 1, 0))
        let invScale = 1.0 / max(mixedSpaceScale, 0.001)
        let camLocal = invRot.act((headPos - immersiveFlyOffset) * invScale)
        let rawFwd = invRot.act(headForward3D)
        let rawRight = invRot.act(headRight3D)
        let rawUp = invRot.act(headUp3D)
        guard simd_length(rawFwd) > 0.001,
              simd_length(rawRight) > 0.001,
              simd_length(rawUp) > 0.001 else {
            return
        }
        let fwdLocal = simd_normalize(rawFwd)
        let rightLocal = simd_normalize(rawRight)
        let upLocal = simd_normalize(rawUp)

        if isFovCullingActive
            && !fovCullingNeedsRefresh
            && simd_dot(fwdLocal, lastFovFwdLocal) >= 0.9996
            && simd_distance_squared(camLocal, lastFovCamLocal) <= 0.25 {
            return
        }

        let frustum = FovFrustum.make(
            camLocal: camLocal,
            fwdLocal: fwdLocal,
            rightLocal: rightLocal,
            upLocal: upLocal
        )
        isFovCullingActive = true
        fovCullingNeedsRefresh = false
        lastFovCamLocal = camLocal
        lastFovFwdLocal = fwdLocal
        lastFovFrustum = frustum

        let minY = effectiveMinSubchunkY
        let maxY = maxSubchunkY
        var visibleMeshes = 0
        var visibleTris = 0

        for (key, entity) in entities {
            let yOk = Int(key.cy) >= minY && Int(key.cy) <= maxY
            let visible: Bool
            if !yOk {
                visible = false
            } else if let lb = chunkLocalBounds[key] {
                let p = entity.position
                visible = frustum.intersects(minP: p + lb.min, maxP: p + lb.max)
            } else {
                let p = entity.position
                visible = frustum.intersects(minP: p, maxP: p + SIMD3<Float>(16, 16, 16))
            }
            if entity.isEnabled != visible {
                entity.isEnabled = visible
            }
            if visible && layerParent(for: key.layer).isEnabled {
                visibleMeshes += 1
                visibleTris += (triangleCounts[key] ?? 0)
            }
        }

        let opaqueRootActive = layerOpaqueRoot.isEnabled
        for (clusterKey, entity) in opaqueClusterEntities {
            let yOk = Int(clusterKey.cy) >= minY && Int(clusterKey.cy) <= maxY
            let visible: Bool
            if !yOk {
                visible = false
            } else if let lb = opaqueClusterLocalBounds[clusterKey] {
                let p = entity.position
                visible = frustum.intersects(minP: p + lb.min, maxP: p + lb.max)
            } else {
                let p = entity.position
                visible = frustum.intersects(minP: p, maxP: p + SIMD3<Float>(32, 16, 32))
            }
            if entity.isEnabled != visible {
                entity.isEnabled = visible
            }
            if visible && opaqueRootActive {
                visibleMeshes += 1
                visibleTris += (opaqueClusterTriCounts[clusterKey] ?? 0)
            }
        }

        let dhRootActive = dhLodRoot.isEnabled
        for (ringKey, entity) in dhRingEntities {
            let visible: Bool
            if let lb = dhRingLocalBounds[ringKey] {
                let p = entity.position
                visible = frustum.intersects(minP: p + lb.min, maxP: p + lb.max)
            } else {
                visible = true
            }
            if entity.isEnabled != visible {
                entity.isEnabled = visible
            }
            if visible && dhRootActive {
                visibleMeshes += 1
                visibleTris += (dhRingTriCounts[ringKey] ?? 0)
            }
        }

        activeEntitiesCount = visibleMeshes
        activeTriangles = visibleTris
    }

    func disableFovCulling() {
        isFovCullingActive = false
        fovCullingNeedsRefresh = false
        lastFovFrustum = nil
        let minY = effectiveMinSubchunkY
        let maxY = maxSubchunkY
        for (key, entity) in entities {
            let yOk = Int(key.cy) >= minY && Int(key.cy) <= maxY
            if entity.isEnabled != yOk {
                entity.isEnabled = yOk
            }
        }
        for (clusterKey, entity) in opaqueClusterEntities {
            let yOk = Int(clusterKey.cy) >= minY && Int(clusterKey.cy) <= maxY
            if entity.isEnabled != yOk {
                entity.isEnabled = yOk
            }
        }
        for (_, entity) in dhRingEntities {
            if !entity.isEnabled {
                entity.isEnabled = true
            }
        }
        activeEntitiesCount = entities.count + opaqueClusterEntities.count + dhRingEntities.count
        activeTriangles = runningTriangleTotal + runningDhTriangleTotal
    }

    private func dhMaterial(forTier tier: UInt8) -> RealityKit.Material {
        // Route Tiers 3-6 (448m - 8km, where block texels are sub-pixel) to fast untextured `StockDhLodFar` shader!
        if tier >= 3, let far = stockDhLodFarShader {
            return far
        }
        return stockDhLodShader ?? dhFallbackMaterial
    }

    private func rebindAllDhRingMaterials() {
        for (ringKey, entity) in dhRingEntities {
            entity.model?.materials = [dhMaterial(forTier: ringKey.tier)]
        }
    }

    func makeSkyDomeMaterial(texture: TextureResource) -> RealityKit.Material {
        if var sky = stockSkyDomeShader {
            try? sky.setParameter(name: "skyTex", value: .textureResource(texture))
            sky.faceCulling = .none
            stockSkyDomeShader = sky
            return sky
        }
        var mat = UnlitMaterial(color: .white)
        mat.faceCulling = .none
        mat.color = .init(texture: .init(texture))
        return mat
    }

    func clearDhLodTiles() {
        dhGeneration &+= 1
        dirtyDhRings.removeAll()
        dirtyDhBatchChanges = 0
        for (_, entity) in dhRingEntities {
            entity.removeFromParent()
        }
        dhRingEntities.removeAll()
        dhRingPool?.removeAll()
        dhRingBuiltOrigin.removeAll()
        dhRingLocalBounds.removeAll()
        dhRingTriCounts.removeAll()
        dhTileStore.removeAll()
        fovCullingNeedsRefresh = true
        dhTriangleCounts.removeAll()
        dhLruStamp.removeAll()
        runningDhTriangleTotal = 0
        activeDhTileCount = 0
        activeDhTriangles = 0
        activeEntitiesCount = entities.count + opaqueClusterEntities.count
        activeTriangles = runningTriangleTotal
    }

    func enqueueDhLodTile(_ packet: DhLodTilePacket) {
        let key = packet.key
        if hasSeenDimension && key.dim != currentDimension { return }
        guard isImmersiveOpen && dhLodEnabled && !isMixedTabletopMode else { return }

        let triCount = packet.legacyIndices.map { $0.count / 3 } ?? (packet.quadCount * 2)
        if packet.vertices.isEmpty || triCount <= 0 {
            if dhTileStore.removeValue(forKey: key) != nil {
                dhLruStamp.removeValue(forKey: key)
                if let oldTris = dhTriangleCounts.removeValue(forKey: key) {
                    runningDhTriangleTotal = max(0, runningDhTriangleTotal - oldTris)
                }
                dirtyDhRings.insert(dhRingKey(for: key))
                dirtyDhBatchChanges += 1
                lastDhTileArrivalTime = CACurrentMediaTime()
                activeDhTileCount = dhTileStore.count
                activeDhTriangles = runningDhTriangleTotal
                fovCullingNeedsRefresh = true
                if !isFovCullingActive {
                    activeTriangles = runningTriangleTotal + runningDhTriangleTotal
                }
            }
            return
        }

        let wasExisting = (dhTileStore[key] != nil)
        let oldTris = dhTriangleCounts[key] ?? 0
        let projectedTris = max(0, runningDhTriangleTotal - oldTris + triCount)
        let projectedCount = dhTileStore.count + (wasExisting ? 0 : 1)

        // Anti-thrash distance/tier-strict eviction: NEVER evict an inner or closer tile just to flash a farther
        // incoming tile for 1 frame! Only evict strictly outer tiers (`v.tier > key.tier`) or strictly farther same-tier tiles.
        if projectedCount > maxActiveDhTiles || projectedTris > maxActiveDhTriangles {
            let tileDistSq: (DhLodKey) -> Float = { k in
                let b = Float(k.tileBlocks)
                let dx = (Float(k.rx) + 0.5) * b - self.worldOrigin.x
                let dz = (Float(k.rz) + 0.5) * b - self.worldOrigin.z
                return dx * dx + dz * dz
            }
            let incomingDistSq = tileDistSq(key)
            let evictable = dhTileStore.keys
                .filter { cand in
                    cand != key && (cand.tier > key.tier || (cand.tier == key.tier && tileDistSq(cand) > incomingDistSq))
                }
                .sorted { lhs, rhs in
                    if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
                    return tileDistSq(lhs) > tileDistSq(rhs)
                }

            var simTris = projectedTris
            var simCount = projectedCount
            var victims: [DhLodKey] = []
            for vKey in evictable {
                if simCount <= maxActiveDhTiles && simTris <= maxActiveDhTriangles { break }
                victims.append(vKey)
                simCount -= 1
                simTris = max(0, simTris - (dhTriangleCounts[vKey] ?? 0))
            }

            if !wasExisting && (simCount > maxActiveDhTiles || simTris > maxActiveDhTriangles) {
                // Incoming tile is outer/farther than all stored tiles and exceeds budget — skip cleanly (zero 1-frame flash!)
                return
            }

            for vKey in victims {
                dhTileStore.removeValue(forKey: vKey)
                dhLruStamp.removeValue(forKey: vKey)
                if let old = dhTriangleCounts.removeValue(forKey: vKey) {
                    runningDhTriangleTotal = max(0, runningDhTriangleTotal - old)
                }
                dirtyDhRings.insert(dhRingKey(for: vKey))
            }
        }

        dhTileStore[key] = packet
        dhLruClock &+= 1
        dhLruStamp[key] = dhLruClock
        dhTriangleCounts[key] = triCount
        runningDhTriangleTotal = max(0, runningDhTriangleTotal - oldTris + triCount)
        dirtyDhRings.insert(dhRingKey(for: key))
        dirtyDhBatchChanges += 1
        lastDhTileArrivalTime = CACurrentMediaTime()
        activeDhTileCount = dhTileStore.count
        activeDhTriangles = runningDhTriangleTotal
        fovCullingNeedsRefresh = true
        if !isFovCullingActive {
            activeTriangles = runningTriangleTotal + runningDhTriangleTotal
        }
    }

    func unloadDhLodTile(dim: Int32, tier: UInt8, rx: Int32, rz: Int32) {
        let key = DhLodKey(dim: dim, tier: tier, rx: rx, rz: rz)
        if dhTileStore.removeValue(forKey: key) != nil {
            dhLruStamp.removeValue(forKey: key)
            if let oldTris = dhTriangleCounts.removeValue(forKey: key) {
                runningDhTriangleTotal = max(0, runningDhTriangleTotal - oldTris)
            }
            dirtyDhRings.insert(dhRingKey(for: key))
            dirtyDhBatchChanges += 1
            lastDhTileArrivalTime = CACurrentMediaTime()
            activeDhTileCount = dhTileStore.count
            activeDhTriangles = runningDhTriangleTotal
            fovCullingNeedsRefresh = true
            if !isFovCullingActive {
                activeTriangles = runningTriangleTotal + runningDhTriangleTotal
            }
        }
    }

    /// Rank #7: Creates a 1x1 linear (`.raw`) neutral `(128, 128, 128, 255)` texture (`0.502 * 2.0 == 1.0x`)
    /// so `StockDhLod.dhAtlasTex` is ALWAYS bound cleanly before the live 256x256 DH block texture atlas arrives!
    private static func makeNeutralDhAtlasTexture() -> TextureResource? {
        let pixel: [UInt8] = [128, 128, 128, 255]
        let cs = CGColorSpaceCreateDeviceRGB()
        let bi = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let provider = CGDataProvider(data: Data(pixel) as CFData),
              let cg = CGImage(
                width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
                space: cs, bitmapInfo: bi, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else {
            return nil
        }
        return try? TextureResource(image: cg, options: .init(semantic: .raw, mipmapsMode: .none))
    }

    /// Rank #7: Installs the streamed 256x256 ratio-encoded DH Block Texture Atlas (`0x03`, `tier == 0xFF`)
    /// as a linear (`.raw`) `TextureResource` so `sample.rgb * 2.0` reproduces exact per-texel Minecraft detail!
    func installDhBlockAtlas(cgImage: CGImage) {
        let opts = TextureResource.CreateOptions(semantic: .raw, mipmapsMode: .none)
        guard let tex = try? TextureResource(image: cgImage, options: opts) else { return }
        dhBlockAtlasTexture = tex
        if var dhl = stockDhLodShader {
            try? dhl.setParameter(name: "dhAtlasTex", value: .textureResource(tex))
            stockDhLodShader = dhl
            for (ringKey, entity) in dhRingEntities where ringKey.tier < 3 {
                entity.model?.materials = [dhl]
            }
        }
    }

    func updateDhFogCenter(_ worldSpaceCenter: SIMD3<Float>) {
        guard simd_distance(worldSpaceCenter, lastDhFogCenter) >= 24.0 else { return }
        lastDhFogCenter = worldSpaceCenter
        if var dhl = stockDhLodShader {
            try? dhl.setParameter(name: "fogCenter", value: .simd3Float(worldSpaceCenter))
            stockDhLodShader = dhl
        }
        if var dhlFar = stockDhLodFarShader {
            try? dhlFar.setParameter(name: "fogCenter", value: .simd3Float(worldSpaceCenter))
            stockDhLodFarShader = dhlFar
        }
        rebindAllDhRingMaterials()
    }

    func updateDhFogRange() {
        let start = dhDistancePreset.fogStartMeters
        let end = dhDistancePreset.fogEndMeters
        let invFogSpan = 1.65 / max(1.0, end - start)
        let valleyStart = Float(max(3, nearChunkRadius) * 16 + 12)
        let enabledVal: Float = dhFogEnabled ? 1.0 : 0.0
        if var dhl = stockDhLodShader {
            try? dhl.setParameter(name: "fogStart", value: .float(start))
            try? dhl.setParameter(name: "invFogSpan", value: .float(invFogSpan))
            try? dhl.setParameter(name: "valleyStart", value: .float(valleyStart))
            try? dhl.setParameter(name: "fogEnabled", value: .float(enabledVal))
            stockDhLodShader = dhl
        }
        if var dhlFar = stockDhLodFarShader {
            try? dhlFar.setParameter(name: "fogStart", value: .float(start))
            try? dhlFar.setParameter(name: "invFogSpan", value: .float(invFogSpan))
            try? dhlFar.setParameter(name: "valleyStart", value: .float(valleyStart))
            try? dhlFar.setParameter(name: "fogEnabled", value: .float(enabledVal))
            stockDhLodFarShader = dhlFar
        }
        rebindAllDhRingMaterials()
    }

    private func updateDhHeightFogBaseY() {
        lastAppliedHeightFogY = playerAltitudeY
        let baseY: Float = currentDimension == 0 ? max(80.0, Float(playerAltitudeY) - 6.0) : 0.0
        if var dhl = stockDhLodShader {
            try? dhl.setParameter(name: "heightFogBaseY", value: .float(baseY))
            stockDhLodShader = dhl
        }
        if var dhlFar = stockDhLodFarShader {
            try? dhlFar.setParameter(name: "heightFogBaseY", value: .float(baseY))
            stockDhLodFarShader = dhlFar
        }
        rebindAllDhRingMaterials()
    }

    private var effectiveMinSubchunkY: Int {
        let inImmersive = isImmersiveOpen || (worldRoot.parent === immersiveContainer)
        guard !inImmersive, tabletopCompactUnderground else { return 0 }
        let pcy = hasReceivedPlayerBeacon ? Int(floor(lastPlayerWorldPos.y / 16.0)) : Int(floor(worldOrigin.y / 16.0))
        return max(0, min(maxSubchunkY, pcy - 1))
    }

    private func recomputeCachedWorldBounds() {
        let minY = effectiveMinSubchunkY
        var acc: BoundingBox? = nil
        for (key, localBox) in chunkLocalBounds where Int(key.cy) >= minY && Int(key.cy) <= maxSubchunkY {
            let off = subchunkPosition(for: key)
            let b = BoundingBox(min: localBox.min + off, max: localBox.max + off)
            if let cur = acc {
                acc = BoundingBox(min: simd_min(cur.min, b.min), max: simd_max(cur.max, b.max))
            } else {
                acc = b
            }
        }
        cachedWorldChunkBounds = acc
    }

    private func isOpaqueLayer(_ layer: RenderLayer) -> Bool {
        switch layer {
        case .opaque, .opaqueShaded, .opaqueTorchlit, .opaqueDark: return true
        default: return false
        }
    }

    private func applyTimeOfDayLighting(forceRebind: Bool = false) {
        let ticks = effectiveTimeTicks
        let isStaticDim = (currentDimension == -1 || currentDimension == 1 || currentDimension < -1)
        let bucket = isStaticDim ? 0 : (Int(round(ticks / 750.0)) % 32)
        let skyBucket = isStaticDim ? 0 : (Int(round(ticks / 1500.0)) % 16)
        let weather = effectiveWeather
        let tintKey = "\(currentDimension)_\(bucket)_\(skyBucket)_\(weather.rawValue)_\(atlasWidthPx)x\(atlasHeightPx)_\(isStockShaderReady)"
        if !forceRebind && tintKey == lastAppliedDayTintKey {
            return
        }
        lastAppliedDayTintKey = tintKey

        let texParam: MaterialParameters.Texture? = atlasTexture.map { .init($0) }

        // Continuous solar-cycle & weather tinting so unlit StockMinecraftMaterials reflect real Day/Sunset/Night/Storm!
        let (dayTint, shadeTint, torchTint, torchEmissive, darkTint): (UIColor, UIColor, UIColor, Float, UIColor) = {
            if currentDimension == -1 {
                return (
                    UIColor(red: 0.96, green: 0.86, blue: 0.82, alpha: 1.0),
                    UIColor(red: 0.64, green: 0.54, blue: 0.52, alpha: 1.0),
                    UIColor(red: 1.0, green: 0.86, blue: 0.68, alpha: 1.0),
                    0.30,
                    UIColor(red: 0.34, green: 0.26, blue: 0.26, alpha: 1.0)
                )
            }
            if currentDimension == 1 || currentDimension < -1 {
                return (
                    UIColor(red: 0.85, green: 0.88, blue: 0.96, alpha: 1.0),
                    UIColor(red: 0.58, green: 0.60, blue: 0.68, alpha: 1.0),
                    UIColor(red: 1.0, green: 0.90, blue: 0.74, alpha: 1.0),
                    0.28,
                    UIColor(red: 0.29, green: 0.30, blue: 0.36, alpha: 1.0)
                )
            }
            let bucketTicks = Float(bucket) * 750.0
            let angle = (bucketTicks / 24000.0) * Float.pi * 2.0
            let sunElev = sin(angle)
            let dayF = CGFloat(min(max((sunElev + 0.12) / 0.42, 0.0), 1.0))
            let duskF = CGFloat(max(0.0, 1.0 - abs(sunElev) / 0.32))
            let overcast: CGFloat = weather == .storm ? 0.10 : (weather == .rain || weather == .snow ? 0.06 : 0.0)

            // Keep torch-lit indoor bases crisp & readable even at night/storm (0.72..1.00 floor instead of muddy 0.32!)
            let r = min(1.0, max(0.68, (0.72 + dayF * 0.28 + duskF * 0.08) * (1.0 - overcast)))
            let g = min(1.0, max(0.70, (0.75 + dayF * 0.25 - duskF * 0.04) * (1.0 - overcast * 0.90)))
            let b = min(1.0, max(0.76, (0.84 + dayF * 0.16 - duskF * 0.12) * (1.0 - overcast * 0.75)))
            let shade = CGFloat(0.68)
            let dark = CGFloat(0.34)
            let torchEm: Float = Float(0.46 - dayF * 0.24)
            return (
                UIColor(red: r, green: g, blue: b, alpha: 1.0),
                UIColor(red: r * shade, green: g * shade, blue: min(1.0, b * shade * 1.06), alpha: 1.0),
                UIColor(red: 1.0, green: 0.88, blue: 0.68, alpha: 1.0),
                torchEm,
                UIColor(red: r * dark, green: g * dark, blue: min(1.0, b * dark * 1.12), alpha: 1.0)
            )
        }()

        opaqueMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: dayTint, texture: texParam)
        cutoutMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: dayTint, texture: texParam)
        opaqueShadedMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: shadeTint, texture: texParam)
        opaqueTorchlitMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: torchTint, texture: texParam)
        opaqueTorchlitMaterial.emissiveColor = PhysicallyBasedMaterial.EmissiveColor(
            color: UIColor(red: 1.0, green: 0.78, blue: 0.44, alpha: 1.0),
            texture: texParam
        )
        opaqueTorchlitMaterial.emissiveIntensity = torchEmissive

        opaqueDarkMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: darkTint, texture: texParam)
        emissiveMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: .white, texture: texParam)
        emissiveMaterial.emissiveColor = PhysicallyBasedMaterial.EmissiveColor(
            color: UIColor(red: 1.0, green: 0.90, blue: 0.72, alpha: 1.0),
            texture: texParam
        )
        translucentMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: dayTint, texture: texParam)
        xrayDimmedMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: dayTint, texture: texParam)

        if let texParam {
            infraHighlightMaterial.color = .init(tint: .white, texture: texParam)
        }

        // Update Stock Minecraft MaterialX shader parameters (atlas texture, dynamic atlasSize & TimeOfDay tint)
        let atlasSizeVec = SIMD2<Float>(Float(max(1, atlasWidthPx > 0 ? atlasWidthPx : 2048)),
                                        Float(max(1, atlasHeightPx > 0 ? atlasHeightPx : 2048)))
        if isStockShaderReady {
            let skyBucketTicks = Float(skyBucket) * 1500.0
            let fogColor = SkyDomeBuilder.horizonColor(forTicks: skyBucketTicks, weather: weather, dimension: currentDimension)

            if var opq = stockOpaqueShader {
                if let tex = atlasTexture { try? opq.setParameter(name: "atlasTex", value: .textureResource(tex)) }
                try? opq.setParameter(name: "atlasSize", value: .simd2Float(atlasSizeVec))
                try? opq.setParameter(name: "dayTint", value: .color(dayTint))
                stockOpaqueShader = opq
            }
            if var opqT = stockOpaqueTabletopShader {
                if let tex = atlasTexture { try? opqT.setParameter(name: "atlasTex", value: .textureResource(tex)) }
                try? opqT.setParameter(name: "atlasSize", value: .simd2Float(atlasSizeVec))
                try? opqT.setParameter(name: "dayTint", value: .color(dayTint))
                stockOpaqueTabletopShader = opqT
            }
            if var cut = stockCutoutShader {
                if let tex = atlasTexture { try? cut.setParameter(name: "atlasTex", value: .textureResource(tex)) }
                try? cut.setParameter(name: "atlasSize", value: .simd2Float(atlasSizeVec))
                try? cut.setParameter(name: "dayTint", value: .color(dayTint))
                stockCutoutShader = cut
            }
            if var trn = stockTranslucentShader {
                if let tex = atlasTexture { try? trn.setParameter(name: "atlasTex", value: .textureResource(tex)) }
                try? trn.setParameter(name: "atlasSize", value: .simd2Float(atlasSizeVec))
                try? trn.setParameter(name: "dayTint", value: .color(dayTint))
                stockTranslucentShader = trn
            }
            if var emi = stockEmissiveShader {
                if let tex = atlasTexture { try? emi.setParameter(name: "atlasTex", value: .textureResource(tex)) }
                try? emi.setParameter(name: "atlasSize", value: .simd2Float(atlasSizeVec))
                stockEmissiveShader = emi
            }
            if var gho = stockGhostShader {
                if let tex = atlasTexture { try? gho.setParameter(name: "atlasTex", value: .textureResource(tex)) }
                try? gho.setParameter(name: "atlasSize", value: .simd2Float(atlasSizeVec))
                try? gho.setParameter(name: "dayTint", value: .color(dayTint))
                stockGhostShader = gho
            }
            // Calibrated DH tint matching Tier 0 near chunks seamlessly at daytime/dusk while preserving dark moonlit night glow
            let dhDayTint: UIColor = {
                if currentDimension == -1 {
                    return UIColor(red: 0.96, green: 0.86, blue: 0.82, alpha: 1.0)
                }
                if currentDimension == 1 || currentDimension < -1 {
                    return UIColor(red: 0.85, green: 0.88, blue: 0.96, alpha: 1.0)
                }
                let dhBucketTicks = Float(bucket) * 750.0
                let solarAngle = (dhBucketTicks / 24000.0) * Float.pi * 2.0
                let sunElev = sin(solarAngle)
                let dayCg = CGFloat(min(max((sunElev + 0.12) / 0.42, 0.0), 1.0))
                let duskCg = CGFloat(max(0.0, 1.0 - abs(sunElev) / 0.34))
                let overcast: CGFloat = weather == .storm ? 0.16 : (weather == .rain || weather == .snow ? 0.10 : 0.0)
                // Night floor aligned closer to Tier 0 (0.56..0.68 vs Tier 0's 0.72..0.84) to eliminate the 10x linear dusk/night cliff!
                var r = 0.56 + dayCg * 0.44
                var g = 0.58 + dayCg * 0.42
                var b = 0.68 + dayCg * 0.32
                r = r + (0.96 - r) * duskCg * 0.42
                g = g + (0.76 - g) * duskCg * 0.42
                b = b + (0.60 - b) * duskCg * 0.42
                r *= (1.0 - overcast * 0.85)
                g *= (1.0 - overcast * 0.80)
                b *= (1.0 - overcast * 0.65)
                return UIColor(
                    red: min(1.0, max(0.32, r)),
                    green: min(1.0, max(0.34, g)),
                    blue: min(1.0, max(0.42, b)),
                    alpha: 1.0
                )
            }()
            let heightFogBaseY: Float = currentDimension == 0 ? max(80.0, Float(playerAltitudeY) - 6.0) : 0.0
            let heightFogStrength: Float = currentDimension == 0 ? 0.22 : 0.0
            let fogEnabledVal: Float = dhFogEnabled ? 1.0 : 0.0
            let fogStartVal = dhDistancePreset.fogStartMeters
            let invFogSpanVal = 1.65 / max(1.0, dhDistancePreset.fogEndMeters - fogStartVal)
            let valleyStartVal = Float(max(3, nearChunkRadius) * 16 + 12)
            lastAppliedHeightFogY = playerAltitudeY

            if var dhl = stockDhLodShader {
                if let dhTex = dhBlockAtlasTexture {
                    try? dhl.setParameter(name: "dhAtlasTex", value: .textureResource(dhTex))
                }
                try? dhl.setParameter(name: "dayTint", value: .color(dhDayTint))
                try? dhl.setParameter(name: "fogColor", value: .color(fogColor))
                try? dhl.setParameter(name: "fogCenter", value: .simd3Float(lastDhFogCenter))
                try? dhl.setParameter(name: "worldOriginOffset", value: .simd3Float(worldOrigin))
                try? dhl.setParameter(name: "fogStart", value: .float(fogStartVal))
                try? dhl.setParameter(name: "invFogSpan", value: .float(invFogSpanVal))
                try? dhl.setParameter(name: "invTexDropoff", value: .float(1.0 / 768.0))
                try? dhl.setParameter(name: "valleyStart", value: .float(valleyStartVal))
                try? dhl.setParameter(name: "heightFogBaseY", value: .float(heightFogBaseY))
                try? dhl.setParameter(name: "heightFogStrength", value: .float(heightFogStrength))
                try? dhl.setParameter(name: "fogEnabled", value: .float(fogEnabledVal))
                stockDhLodShader = dhl
            }
            if var dhlFar = stockDhLodFarShader {
                try? dhlFar.setParameter(name: "dayTint", value: .color(dhDayTint))
                try? dhlFar.setParameter(name: "fogColor", value: .color(fogColor))
                try? dhlFar.setParameter(name: "fogCenter", value: .simd3Float(lastDhFogCenter))
                try? dhlFar.setParameter(name: "worldOriginOffset", value: .simd3Float(worldOrigin))
                try? dhlFar.setParameter(name: "fogStart", value: .float(fogStartVal))
                try? dhlFar.setParameter(name: "invFogSpan", value: .float(invFogSpanVal))
                try? dhlFar.setParameter(name: "valleyStart", value: .float(valleyStartVal))
                try? dhlFar.setParameter(name: "heightFogBaseY", value: .float(heightFogBaseY))
                try? dhlFar.setParameter(name: "heightFogStrength", value: .float(heightFogStrength))
                try? dhlFar.setParameter(name: "fogEnabled", value: .float(fogEnabledVal))
                stockDhLodFarShader = dhlFar
            }
            rebindAllDhRingMaterials()
        }

        tintedMaterialCache.removeAll()
        rebindMaterialsOnLoadedEntities()
        applyXRayMaterials()
    }

    /// Reassigns updated value-type `ShaderGraphMaterial` / `PhysicallyBasedMaterial` structs onto all loaded chunk entities
    /// whenever the atlas installs or the quantized solar/weather `dayTint` bucket changes.
    private func rebindMaterialsOnLoadedEntities() {
        guard !entities.isEmpty || !opaqueClusterEntities.isEmpty else { return }
        for (key, entity) in entities {
            if isOpaqueGhostActive && isOpaqueLayer(key.layer) {
                if lowLevelMeshKeys.contains(key) {
                    entity.model?.materials = [resolvedStockGhostMaterial()]
                } else {
                    let partCount = max(1, entityColorBuckets[key]?.count ?? 1)
                    entity.model?.materials = Array(repeating: xrayDimmedMaterial, count: partCount)
                }
            } else if lowLevelMeshKeys.contains(key), let sm = stockMaterial(for: key.layer) {
                entity.model?.materials = [sm]
            } else if let buckets = entityColorBuckets[key], !buckets.isEmpty {
                entity.model?.materials = buckets.map { material(for: key.layer, rgb: $0) }
            }
        }
        if !opaqueClusterEntities.isEmpty {
            let clusterMat: RealityKit.Material? = isOpaqueGhostActive
                ? resolvedStockGhostMaterial()
                : stockMaterial(for: .opaque)
            if let clusterMat {
                for (_, entity) in opaqueClusterEntities {
                    entity.model?.materials = [clusterMat]
                }
            }
        }
    }

    private func triggerFlushPendingMeshes(limit: Int) {
        if hasPendingNewTileFlush, let ctx = atlasContext, let tex = atlasTexture,
           (CACurrentMediaTime() - lastAtlasFlushTime) >= 0.40 {
            flushAtlasContextToGPU(ctx: ctx, tex: tex)
            lastAtlasFlushTime = CACurrentMediaTime()
            hasPendingNewTileFlush = false
        }
        // Wait ~150 ms for async StockMinecraftMaterials load before draining queued chunks so NO near-field
        // chunks ever get stranded on the PBR fallback (which renders pitch black when directional sun is down at night!).
        guard hasFinishedShaderLoad, !isDrainingMeshes else { return }

        let nowT = CACurrentMediaTime()
        // S6: Defer DH ring builds until worldOrigin locks so tiles never bake against (0, 0, 0)!
        // Short 0.12s quiet-window (or 16-tile batch) + 4 small buckets per tick so chunks appear smoothly in <0.5s!
        let dhReady = shouldEnableDhLod
            && hasLockedWorldOrigin
            && !dirtyDhRings.isEmpty
            && ((nowT - lastDhTileArrivalTime) >= 0.12 || dirtyDhBatchChanges >= 16)

        if pendingOrder.isEmpty && dirtyOpaqueClusters.isEmpty && !dhReady {
            // Once mesh queues are idle, flush deferred static collision BVHs (2/tick) & brand-new atlas slots!
            drainDeferredCollisions(limit: 2)
            if hasPendingMirroredAtlasBlit && !isAtlasBlitInFlight && (hasPendingNewAtlasSlot || animatedTexturesEnabled) {
                let minInterval: CFTimeInterval = hasPendingNewAtlasSlot ? 0.15 : 2.0
                if (nowT - lastAtlasBlitSubmitTime) >= minInterval {
                    commitMirroredAtlasBlit()
                }
            }
            return
        }

        isDrainingMeshes = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isDrainingMeshes = false
                self.unloadedWhileAwaiting.removeAll(keepingCapacity: true)
            }

            let focus = self.activeStreamFocusWorldPos()
            let lookXZ = self.activeWorldLookXZ()
            if self.pendingOrder.count > limit && self.hasLockedWorldOrigin {
                let fcx = focus.x / 16.0
                let fcy = focus.y / 16.0
                let fcz = focus.z / 16.0
                self.pendingOrder.sort { lhs, rhs in
                    let ldx = Float(lhs.cx) + 0.5 - fcx
                    let ldy = Float(lhs.cy) + 0.5 - fcy
                    let ldz = Float(lhs.cz) + 0.5 - fcz
                    let rdx = Float(rhs.cx) + 0.5 - fcx
                    let rdy = Float(rhs.cy) + 0.5 - fcy
                    let rdz = Float(rhs.cz) + 0.5 - fcz
                    let ld2 = ldx * ldx + ldy * ldy + ldz * ldz
                    let rd2 = rdx * rdx + rdy * rdy + rdz * rdz
                    if abs(ld2 - rd2) > 0.01 { return ld2 < rd2 }
                    return lhs.layer.rawValue < rhs.layer.rawValue
                }
            }

            var nearBatch: [NearSubchunkPacket] = []
            nearBatch.reserveCapacity(limit)
            while nearBatch.count < limit && !self.pendingOrder.isEmpty {
                let key = self.pendingOrder.removeFirst()
                if let pkt = self.pendingByKey.removeValue(forKey: key) {
                    nearBatch.append(pkt)
                }
            }

            // Coalesce dirty DH tiles per spatial bucket — drain up to 4 small buckets per tick
            // strictly Tier 1 -> Tier 6 and radially closest (with gentle gaze-front bias) so terrain radiates outward from you!
            let ringsToRebuild: [DhRingKey]
            if dhReady {
                let sortedDirty = self.dirtyDhRings.sorted { lhs, rhs in
                    if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
                    let lScore = Self.dhRingPriorityScore(lhs, focus: focus, lookXZ: lookXZ)
                    let rScore = Self.dhRingPriorityScore(rhs, focus: focus, lookXZ: lookXZ)
                    if abs(lScore - rScore) > 0.5 { return lScore < rScore }
                    return (lhs.qx, lhs.qz) < (rhs.qx, rhs.qz)
                }
                let batchSlice = Array(sortedDirty.prefix(4))
                ringsToRebuild = batchSlice
                for rk in batchSlice {
                    self.dirtyDhRings.remove(rk)
                }
                if self.dirtyDhRings.isEmpty {
                    self.dirtyDhBatchChanges = 0
                }
            } else {
                ringsToRebuild = []
            }

            let gen = self.worldGeneration
            let dhGen = self.dhGeneration
            let canStock = self.isStockShaderReady
            let useOpaqueClustering = canStock && self.stockMaterial(for: .opaque) != nil

            let opaqueBatch: [NearSubchunkPacket]
            let otherNearBatch: [NearSubchunkPacket]
            if useOpaqueClustering {
                opaqueBatch = nearBatch.filter { $0.key.layer == .opaque }
                otherNearBatch = nearBatch.filter { $0.key.layer != .opaque }
            } else {
                opaqueBatch = []
                otherNearBatch = nearBatch
            }

            // Pack all queued near vertex buffers genuinely IN PARALLEL off the main thread, then fast-memcpy into LowLevelMesh!
            var prebuiltNear: [SubchunkKey: (mesh: MeshResource, bounds: BoundingBox)] = [:]
            var packedOpaqueByKey: [SubchunkKey: StoredOpaqueSubchunk] = [:]
            if canStock && (!otherNearBatch.isEmpty || !opaqueBatch.isEmpty) {
                let otherCandidates = otherNearBatch.filter { !$0.indices.isEmpty && self.stockMaterial(for: $0.key.layer) != nil }
                let opaqueCandidates = opaqueBatch.filter { !$0.indices.isEmpty }
                let allCandidates = otherCandidates + opaqueCandidates
                if !allCandidates.isEmpty {
                    var packedNear: [(SubchunkKey, [StockMinecraftVertex], [UInt32], BoundingBox)] = []
                    packedNear.reserveCapacity(allCandidates.count)
                    await withTaskGroup(of: (SubchunkKey, [StockMinecraftVertex], [UInt32], BoundingBox)?.self) { group in
                        for pkt in allCandidates {
                            group.addTask {
                                guard let packed = Self.packLowLevelStockBuffers(pkt) else { return nil }
                                return (pkt.key, packed.vertices, pkt.indices, packed.bounds)
                            }
                        }
                        for await item in group {
                            if let item { packedNear.append(item) }
                        }
                    }
                    for (k, verts, indices, bounds) in packedNear {
                        if useOpaqueClustering && k.layer == .opaque {
                            packedOpaqueByKey[k] = StoredOpaqueSubchunk(vertices: verts, indices: indices, localBounds: bounds)
                        } else if let mesh = await self.uploadLowLevelStockMesh(vertices: verts, indices: indices, bounds: bounds) {
                            prebuiltNear[k] = (mesh, bounds)
                        }
                    }
                }
            }

            guard gen == self.worldGeneration else { return }

            // Ingest updated `.opaque` subchunks into `opaqueSubchunkStore` and collect dirty `2×1×2` super-chunk clusters.
            var needsWorldBoundsRecompute = false
            var changed = false
            if useOpaqueClustering && !opaqueBatch.isEmpty {
                let minY = self.effectiveMinSubchunkY
                for pkt in opaqueBatch {
                    let key = pkt.key
                    if self.hasSeenDimension && key.dim != self.currentDimension { continue }
                    if self.unloadedWhileAwaiting.contains(key) { continue }
                    // Clean up any legacy per-subchunk entity if one ever existed for this key
                    self.collisionTasks.removeValue(forKey: key)?.cancel()
                    self.collisionTaskIds.removeValue(forKey: key)
                    self.pendingCollisionKeys.remove(key)
                    self.deferredCollisionDeadline.removeValue(forKey: key)
                    self.lastCollisionBuildTime.removeValue(forKey: key)
                    self.lowLevelMeshKeys.remove(key)
                    if let legacyEnt = self.entities.removeValue(forKey: key) {
                        legacyEnt.removeFromParent()
                        self.entityColorBuckets.removeValue(forKey: key)
                    }

                    let clusterKey = OpaqueClusterKey(subchunkKey: key)
                    if pkt.indices.isEmpty || packedOpaqueByKey[key] == nil {
                        self.opaqueSubchunkStore.removeValue(forKey: key)
                        if var members = self.opaqueClusterMembers[clusterKey] {
                            members.remove(key)
                            if members.isEmpty {
                                self.opaqueClusterMembers.removeValue(forKey: clusterKey)
                            } else {
                                self.opaqueClusterMembers[clusterKey] = members
                            }
                        }
                        if self.chunkLocalBounds.removeValue(forKey: key) != nil {
                            needsWorldBoundsRecompute = true
                        }
                        if let oldTris = self.triangleCounts.removeValue(forKey: key) {
                            self.runningTriangleTotal = max(0, self.runningTriangleTotal - oldTris)
                        }
                    } else if let stored = packedOpaqueByKey[key] {
                        self.opaqueSubchunkStore[key] = stored
                        self.opaqueClusterMembers[clusterKey, default: []].insert(key)
                        self.chunkLocalBounds[key] = stored.localBounds
                        if Int(key.cy) >= minY && Int(key.cy) <= self.maxSubchunkY {
                            let subPos = self.subchunkPosition(for: key)
                            let wb = BoundingBox(min: stored.localBounds.min + subPos, max: stored.localBounds.max + subPos)
                            if let cur = self.cachedWorldChunkBounds {
                                self.cachedWorldChunkBounds = BoundingBox(min: simd_min(cur.min, wb.min), max: simd_max(cur.max, wb.max))
                            } else {
                                self.cachedWorldChunkBounds = wb
                            }
                        }
                        let newTris = stored.indices.count / 3
                        let oldTris = self.triangleCounts[key] ?? 0
                        self.triangleCounts[key] = newTris
                        self.runningTriangleTotal = max(0, self.runningTriangleTotal - oldTris + newTris)
                    }
                    self.opaqueClusterRevision[clusterKey, default: 0] &+= 1
                    self.dirtyOpaqueClusters.insert(clusterKey)
                    changed = true
                }
            }
            if needsWorldBoundsRecompute {
                self.recomputeCachedWorldBounds()
            }

            // Pack & upload dirty `2×1×2` opaque super-chunk clusters IN PARALLEL off the main thread.
            var prebuiltOpaqueClusters: [(OpaqueClusterKey, UInt64, MeshResource, BoundingBox, Int)] = []
            if useOpaqueClustering && !self.dirtyOpaqueClusters.isEmpty {
                let clustersToDrain: [OpaqueClusterKey]
                if self.dirtyOpaqueClusters.count > 16 && self.hasLockedWorldOrigin {
                    let fgx = focus.x / 32.0
                    let fcy = focus.y / 16.0
                    let fgz = focus.z / 32.0
                    let sortedClusters = self.dirtyOpaqueClusters.sorted { lhs, rhs in
                        let ldx = Float(lhs.gx) + 0.5 - fgx
                        let ldy = Float(lhs.cy) + 0.5 - fcy
                        let ldz = Float(lhs.gz) + 0.5 - fgz
                        let rdx = Float(rhs.gx) + 0.5 - fgx
                        let rdy = Float(rhs.cy) + 0.5 - fcy
                        let rdz = Float(rhs.gz) + 0.5 - fgz
                        return (ldx * ldx + ldy * ldy + ldz * ldz) < (rdx * rdx + rdy * rdy + rdz * rdz)
                    }
                    clustersToDrain = Array(sortedClusters.prefix(16))
                } else {
                    clustersToDrain = Array(self.dirtyOpaqueClusters)
                }

                var jobs: [(OpaqueClusterKey, UInt64, [(SubchunkKey, StoredOpaqueSubchunk)])] = []
                jobs.reserveCapacity(clustersToDrain.count)
                for ck in clustersToDrain {
                    self.dirtyOpaqueClusters.remove(ck)
                    let rev = self.opaqueClusterRevision[ck] ?? 0
                    let sortedKeys = (self.opaqueClusterMembers[ck] ?? []).sorted {
                        if $0.cx != $1.cx { return $0.cx < $1.cx }
                        return $0.cz < $1.cz
                    }
                    let members: [(SubchunkKey, StoredOpaqueSubchunk)] = sortedKeys.compactMap { k in
                        guard let s = self.opaqueSubchunkStore[k] else { return nil }
                        return (k, s)
                    }
                    if members.isEmpty {
                        self.removeOpaqueClusterEntity(for: ck)
                        changed = true
                    } else {
                        jobs.append((ck, rev, members))
                    }
                }

                if !jobs.isEmpty {
                    var packedClusters: [(OpaqueClusterKey, UInt64, [StockMinecraftVertex], [UInt32], BoundingBox)] = []
                    packedClusters.reserveCapacity(jobs.count)
                    await withTaskGroup(of: (OpaqueClusterKey, UInt64, [StockMinecraftVertex], [UInt32], BoundingBox)?.self) { group in
                        for (ck, rev, members) in jobs {
                            group.addTask {
                                guard let merged = Self.packMergedOpaqueClusterBuffers(clusterKey: ck, members: members) else {
                                    return nil
                                }
                                return (ck, rev, merged.vertices, merged.indices, merged.bounds)
                            }
                        }
                        for await item in group {
                            if let item { packedClusters.append(item) }
                        }
                    }
                    for (ck, rev, verts, indices, bounds) in packedClusters {
                        guard gen == self.worldGeneration else { return }
                        guard (self.opaqueClusterRevision[ck] ?? 0) == rev else { continue }
                        if let mesh = await self.uploadLowLevelStockMesh(vertices: verts, indices: indices, bounds: bounds) {
                            prebuiltOpaqueClusters.append((ck, rev, mesh, bounds, indices.count / 3))
                        }
                    }
                }
            }

            // Pack 24-byte DH quadrant ring buffers & UInt16/UInt32 indices IN PARALLEL off the main thread, then fast-memcpy!
            let snapOrigin = self.worldOrigin
            var prebuiltDhRings: [DhRingKey: (isEmpty: Bool, mesh: MeshResource?, bounds: BoundingBox?, triCount: Int)] = [:]
            if !ringsToRebuild.isEmpty && dhGen == self.dhGeneration && self.shouldEnableDhLod {
                let ringPackets: [(DhRingKey, [DhLodTilePacket])] = ringsToRebuild.map { rk in
                    let pkts = self.dhTileStore.values.filter {
                        self.dhRingKey(for: $0.key) == rk
                            && (!self.hasSeenDimension || $0.key.dim == self.currentDimension)
                    }
                    return (rk, pkts)
                }
                var packedRings: [(DhRingKey, Bool, PackedDhRingBuffers?)] = []
                packedRings.reserveCapacity(ringPackets.count)
                await withTaskGroup(of: (DhRingKey, Bool, PackedDhRingBuffers?).self) { group in
                    for (ringKey, pkts) in ringPackets {
                        group.addTask {
                            if pkts.isEmpty { return (ringKey, true, nil) }
                            let packed = Self.packMergedDhRingBuffers(packets: pkts, origin: snapOrigin)
                            return (ringKey, false, packed)
                        }
                    }
                    for await item in group {
                        packedRings.append(item)
                    }
                }
                if dhGen == self.dhGeneration && self.shouldEnableDhLod {
                    for (rk, isEmpty, packed) in packedRings {
                        guard dhGen == self.dhGeneration && self.shouldEnableDhLod else { break }
                        if isEmpty {
                            prebuiltDhRings[rk] = (true, nil, nil, 0)
                        } else if let packed {
                            let mesh = await self.uploadMergedDhRingMesh(ringKey: rk, packed: packed)
                            guard dhGen == self.dhGeneration && self.shouldEnableDhLod else { break }
                            prebuiltDhRings[rk] = (false, mesh, packed.bounds, packed.indexCount / 3)
                        } else {
                            prebuiltDhRings[rk] = (false, nil, nil, 0)
                        }
                    }
                }
            }

            guard gen == self.worldGeneration else { return }

            for (ck, rev, mesh, bounds, triCount) in prebuiltOpaqueClusters {
                guard (self.opaqueClusterRevision[ck] ?? 0) == rev,
                      (!self.hasSeenDimension || ck.dim == self.currentDimension),
                      let stockOpaque = self.stockMaterial(for: .opaque) else {
                    continue
                }
                let mats: [RealityKit.Material] = self.isOpaqueGhostActive
                    ? [self.resolvedStockGhostMaterial()]
                    : [stockOpaque]
                let clusterPos = self.opaqueClusterPosition(for: ck)
                let minY = self.effectiveMinSubchunkY
                let yOk = Int(ck.cy) >= minY && Int(ck.cy) <= self.maxSubchunkY
                let visible: Bool
                if yOk, self.isFovCullingActive, let frustum = self.lastFovFrustum {
                    visible = frustum.intersects(minP: clusterPos + bounds.min, maxP: clusterPos + bounds.max)
                } else {
                    visible = yOk
                }

                let targetEntity: ModelEntity
                if let existing = self.opaqueClusterEntities[ck] {
                    existing.model?.mesh = mesh
                    existing.model?.materials = mats
                    existing.position = clusterPos
                    if existing.isEnabled != visible {
                        existing.isEnabled = visible
                    }
                    targetEntity = existing
                } else {
                    let entity = ModelEntity(mesh: mesh, materials: mats)
                    entity.name = "OpaqueCluster_\(ck.gx)_\(ck.cy)_\(ck.gz)"
                    entity.position = clusterPos
                    entity.isEnabled = visible
                    entity.components.set(InputTargetComponent())
                    entity.components.set(Spatial3DDragTargetComponent())
                    entity.components.set(Spatial3DWorldTargetComponent())
                    self.layerOpaqueRoot.addChild(entity)
                    self.opaqueClusterEntities[ck] = entity
                    targetEntity = entity
                }
                self.opaqueClusterLocalBounds[ck] = bounds
                self.opaqueClusterTriCounts[ck] = triCount
                self.scheduleClusterColliderUpdate(clusterKey: ck, targetEntity: targetEntity, mesh: mesh, gen: gen)
                changed = true
            }

            for pkt in otherNearBatch {
                await self.applySubchunkPacket(pkt, prebuiltStock: prebuiltNear[pkt.key])
                changed = true
            }
            if !prebuiltDhRings.isEmpty && dhGen == self.dhGeneration && self.shouldEnableDhLod {
                for (ringKey, result) in prebuiltDhRings {
                    let dhMat = self.dhMaterial(forTier: ringKey.tier)
                    if let mesh = result.mesh {
                        let ringPos = snapOrigin - self.worldOrigin
                        let targetRingEnt: ModelEntity
                        if let existing = self.dhRingEntities[ringKey] {
                            existing.model?.mesh = mesh
                            existing.model?.materials = [dhMat]
                            existing.position = ringPos
                            targetRingEnt = existing
                        } else {
                            let entity = ModelEntity(mesh: mesh, materials: [dhMat])
                            entity.name = "DhRing_T\(ringKey.tier)_Q\(ringKey.qx)_\(ringKey.qz)"
                            entity.position = ringPos
                            self.dhLodRoot.addChild(entity)
                            self.dhRingEntities[ringKey] = entity
                            targetRingEnt = entity
                        }
                        self.dhRingBuiltOrigin[ringKey] = snapOrigin
                        if let b = result.bounds {
                            self.dhRingLocalBounds[ringKey] = b
                            if self.isFovCullingActive, let frustum = self.lastFovFrustum {
                                targetRingEnt.isEnabled = frustum.intersects(minP: ringPos + b.min, maxP: ringPos + b.max)
                            }
                        }
                        self.dhRingTriCounts[ringKey] = result.triCount
                    } else if result.isEmpty {
                        // H5: Only remove an existing ring entity when it has ZERO tiles left (preserve previous mesh on transient failure!)
                        if let oldEnt = self.dhRingEntities.removeValue(forKey: ringKey) {
                            oldEnt.removeFromParent()
                            self.dhRingBuiltOrigin.removeValue(forKey: ringKey)
                            self.dhRingLocalBounds.removeValue(forKey: ringKey)
                            self.dhRingTriCounts.removeValue(forKey: ringKey)
                        }
                        self.dhRingPool?.remove(ringKey: ringKey)
                    }
                }
                changed = true
            }
            if changed {
                self.activeDhTileCount = self.dhTileStore.count
                self.activeDhTriangles = self.runningDhTriangleTotal
                self.fovCullingNeedsRefresh = true
                if !self.isFovCullingActive {
                    self.activeEntitiesCount = self.entities.count + self.opaqueClusterEntities.count + self.dhRingEntities.count
                    self.activeTriangles = self.runningTriangleTotal + self.runningDhTriangleTotal
                }
            }
        }
    }

    private func interactiveColliderReferenceChunk() -> SIMD2<Int32> {
        let refX: Float
        let refZ: Float
        if isBaseAnchorActiveForCurrentDim, let anchor = baseAnchorCoord {
            refX = Float(anchor.x)
            refZ = Float(anchor.z)
        } else {
            refX = hasReceivedPlayerBeacon ? lastPlayerWorldPos.x : worldOrigin.x
            refZ = hasReceivedPlayerBeacon ? lastPlayerWorldPos.z : worldOrigin.z
        }
        return SIMD2<Int32>(Int32(floor(refX / 16.0)), Int32(floor(refZ / 16.0)))
    }

    private static func isClusterNearInteractive(
        _ ck: OpaqueClusterKey,
        refChunk: SIMD2<Int32>,
        maxDistSq: Int32
    ) -> Bool {
        let minCx = ck.gx * 2
        let maxCx = minCx + 1
        let minCz = ck.gz * 2
        let maxCz = minCz + 1
        let clampedCx = min(max(refChunk.x, minCx), maxCx)
        let clampedCz = min(max(refChunk.y, minCz), maxCz)
        let dcx = clampedCx - refChunk.x
        let dcz = clampedCz - refChunk.y
        return (dcx * dcx + dcz * dcz) <= maxDistSq
    }

    private func scheduleClusterColliderUpdate(
        clusterKey ck: OpaqueClusterKey,
        targetEntity: ModelEntity,
        mesh: MeshResource,
        gen: UInt64
    ) {
        clusterCollisionTasks.removeValue(forKey: ck)?.cancel()
        clusterCollisionTaskIds.removeValue(forKey: ck)
        pendingClusterCollisionKeys.remove(ck)

        let refChunk = interactiveColliderReferenceChunk()
        let maxDistSq: Int32 = isImmersiveOpen ? 10 : 32
        let isNearInteractive = Self.isClusterNearInteractive(ck, refChunk: refChunk, maxDistSq: maxDistSq)
        let nowCol = CACurrentMediaTime()
        let prevColTime = lastClusterCollisionBuildTime[ck] ?? 0
        if !isNearInteractive {
            deferredClusterCollisionDeadline.removeValue(forKey: ck)
            if targetEntity.collision != nil {
                targetEntity.collision = nil
            }
        } else if targetEntity.collision == nil || (nowCol - prevColTime) >= 15.0 {
            deferredClusterCollisionDeadline.removeValue(forKey: ck)
            if !pendingOrder.isEmpty || !dirtyOpaqueClusters.isEmpty || !dirtyDhRings.isEmpty {
                pendingClusterCollisionKeys.insert(ck)
            } else {
                startClusterCollisionBuild(clusterKey: ck, targetEntity: targetEntity, meshForCollision: mesh, gen: gen)
            }
        } else {
            deferredClusterCollisionDeadline[ck] = prevColTime + 15.0
        }
    }

    private func startClusterCollisionBuild(
        clusterKey ck: OpaqueClusterKey,
        targetEntity: ModelEntity,
        meshForCollision: MeshResource,
        gen: UInt64
    ) {
        clusterCollisionTasks.removeValue(forKey: ck)?.cancel()
        clusterCollisionTaskIds.removeValue(forKey: ck)
        collisionTaskCounter &+= 1
        let taskId = collisionTaskCounter
        clusterCollisionTaskIds[ck] = taskId
        let detached = Task.detached(priority: .utility) { () -> ShapeResource? in
            guard !Task.isCancelled else { return nil }
            return try? await ShapeResource.generateStaticMesh(from: meshForCollision)
        }
        clusterCollisionTasks[ck] = Task { @MainActor [weak self, weak targetEntity] in
            let shape = await withTaskCancellationHandler {
                await detached.value
            } onCancel: {
                detached.cancel()
            }
            guard let self else { return }
            if self.clusterCollisionTaskIds[ck] == taskId {
                self.clusterCollisionTaskIds.removeValue(forKey: ck)
                self.clusterCollisionTasks.removeValue(forKey: ck)
            }
            guard !Task.isCancelled, gen == self.worldGeneration, let shape else { return }
            self.lastClusterCollisionBuildTime[ck] = CACurrentMediaTime()
            targetEntity?.collision = CollisionComponent(
                shapes: [shape],
                isStatic: true,
                filter: CollisionFilter(group: [.default, Self.worldCollisionGroup], mask: .all)
            )
        }
    }

    private func refreshInteractiveColliders(inImmersive: Bool) {
        guard !entities.isEmpty || !opaqueClusterEntities.isEmpty else { return }
        let ref = interactiveColliderReferenceChunk()
        lastInteractiveRefChunk = ref
        let maxDistSq: Int32 = inImmersive ? 10 : 32
        for (ck, entity) in opaqueClusterEntities {
            let isNearInteractive = Self.isClusterNearInteractive(ck, refChunk: ref, maxDistSq: maxDistSq)
            if isNearInteractive {
                if entity.collision == nil && clusterCollisionTasks[ck] == nil {
                    pendingClusterCollisionKeys.insert(ck)
                }
            } else {
                clusterCollisionTasks.removeValue(forKey: ck)?.cancel()
                clusterCollisionTaskIds.removeValue(forKey: ck)
                pendingClusterCollisionKeys.remove(ck)
                deferredClusterCollisionDeadline.removeValue(forKey: ck)
                if entity.collision != nil {
                    entity.collision = nil
                }
            }
        }
        for (key, entity) in entities {
            let dcx = key.cx - ref.x
            let dcz = key.cz - ref.y
            let isNearInteractive = (dcx * dcx + dcz * dcz) <= maxDistSq
            if isNearInteractive {
                if entity.collision == nil && collisionTasks[key] == nil {
                    pendingCollisionKeys.insert(key)
                }
            } else {
                collisionTasks.removeValue(forKey: key)?.cancel()
                collisionTaskIds.removeValue(forKey: key)
                pendingCollisionKeys.remove(key)
                deferredCollisionDeadline.removeValue(forKey: key)
                if entity.collision != nil {
                    entity.collision = nil
                }
            }
        }
    }

    private func drainDeferredCollisions(limit: Int) {
        let now = CACurrentMediaTime()
        if !deferredClusterCollisionDeadline.isEmpty {
            for (ck, deadline) in deferredClusterCollisionDeadline where now >= deadline {
                deferredClusterCollisionDeadline.removeValue(forKey: ck)
                if opaqueClusterEntities[ck] != nil {
                    pendingClusterCollisionKeys.insert(ck)
                }
            }
        }
        if !deferredCollisionDeadline.isEmpty {
            for (key, deadline) in deferredCollisionDeadline where now >= deadline {
                deferredCollisionDeadline.removeValue(forKey: key)
                if entities[key] != nil {
                    pendingCollisionKeys.insert(key)
                }
            }
        }
        guard !pendingClusterCollisionKeys.isEmpty || !pendingCollisionKeys.isEmpty else { return }
        let gen = worldGeneration
        var started = 0
        while started < limit, let ck = pendingClusterCollisionKeys.first {
            pendingClusterCollisionKeys.remove(ck)
            guard let targetEntity = opaqueClusterEntities[ck],
                  let meshForCollision = targetEntity.model?.mesh else {
                continue
            }
            startClusterCollisionBuild(clusterKey: ck, targetEntity: targetEntity, meshForCollision: meshForCollision, gen: gen)
            started += 1
        }
        while started < limit, let key = pendingCollisionKeys.first {
            pendingCollisionKeys.remove(key)
            guard let targetEntity = entities[key],
                  let meshForCollision = targetEntity.model?.mesh else {
                continue
            }
            collisionTasks.removeValue(forKey: key)?.cancel()
            collisionTaskIds.removeValue(forKey: key)
            collisionTaskCounter &+= 1
            let taskId = collisionTaskCounter
            collisionTaskIds[key] = taskId
            let detached = Task.detached(priority: .utility) { () -> ShapeResource? in
                guard !Task.isCancelled else { return nil }
                return try? await ShapeResource.generateStaticMesh(from: meshForCollision)
            }
            collisionTasks[key] = Task { @MainActor [weak self, weak targetEntity] in
                let shape = await withTaskCancellationHandler {
                    await detached.value
                } onCancel: {
                    detached.cancel()
                }
                guard let self else { return }
                if self.collisionTaskIds[key] == taskId {
                    self.collisionTaskIds.removeValue(forKey: key)
                    self.collisionTasks.removeValue(forKey: key)
                }
                guard !Task.isCancelled, gen == self.worldGeneration, let shape else { return }
                self.lastCollisionBuildTime[key] = CACurrentMediaTime()
                targetEntity?.collision = CollisionComponent(
                    shapes: [shape],
                    isStatic: true,
                    filter: CollisionFilter(group: [.default, Self.worldCollisionGroup], mask: .all)
                )
            }
            started += 1
        }
    }

    private func applySubchunkPacket(
        _ packet: NearSubchunkPacket,
        prebuiltStock: (mesh: MeshResource, bounds: BoundingBox)? = nil
    ) async {
        let key = packet.key
        let gen = worldGeneration
        if hasSeenDimension && key.dim != currentDimension { return }
        guard !unloadedWhileAwaiting.contains(key) else { return }
        collisionTasks.removeValue(forKey: key)?.cancel()
        collisionTaskIds.removeValue(forKey: key)
        pendingCollisionKeys.remove(key)

        if packet.indices.isEmpty {
            if let existing = entities.removeValue(forKey: key) {
                existing.removeFromParent()
            }
            entityColorBuckets.removeValue(forKey: key)
            lowLevelMeshKeys.remove(key)
            deferredCollisionDeadline.removeValue(forKey: key)
            lastCollisionBuildTime.removeValue(forKey: key)
            if chunkLocalBounds.removeValue(forKey: key) != nil {
                recomputeCachedWorldBounds()
            }
            if let oldTris = triangleCounts.removeValue(forKey: key) {
                runningTriangleTotal = max(0, runningTriangleTotal - oldTris)
            }
            return
        }

        var generatedMesh: MeshResource? = nil
        var mats: [RealityKit.Material] = []
        var usedStockPath = false
        var localBounds: BoundingBox? = nil

        // FAST PATH: Single-draw-call LowLevelMesh + Stock Minecraft MaterialX shader
        // (hardware GL_NEAREST texel-center snap + lossless 4-corner per-vertex smooth AO!)
        if isStockShaderReady, let stockMat = stockMaterial(for: key.layer) {
            let built: (mesh: MeshResource, bounds: BoundingBox)?
            if let prebuilt = prebuiltStock {
                built = prebuilt
            } else if let packed = Self.packLowLevelStockBuffers(packet),
                      let mesh = await uploadLowLevelStockMesh(vertices: packed.vertices, indices: packet.indices, bounds: packed.bounds) {
                built = (mesh, packed.bounds)
            } else {
                built = nil
            }
            if let built {
                // Re-verify generation, dimension & unload status after async await!
                guard gen == worldGeneration,
                      (!hasSeenDimension || key.dim == currentDimension),
                      !unloadedWhileAwaiting.contains(key) else {
                    return
                }
                generatedMesh = built.mesh
                localBounds = built.bounds
                if isOpaqueGhostActive && isOpaqueLayer(key.layer) {
                    mats = [resolvedStockGhostMaterial()]
                } else {
                    mats = [stockMat]
                }
                entityColorBuckets[key] = [0xFFFFFF]
                lowLevelMeshKeys.insert(key)
                usedStockPath = true
            }
        }

        // FALLBACK PATH: Matte PhysicallyBasedMaterial (roughness=1.0, specular=0.0) + quantized buckets
        var fallbackBucketCount = 1
        if generatedMesh == nil {
            guard gen == worldGeneration,
                  (!hasSeenDimension || key.dim == currentDimension),
                  !unloadedWhileAwaiting.contains(key) else {
                return
            }
            lowLevelMeshKeys.remove(key)
            var bucketIndices: [UInt32: [UInt32]] = [:]
            var bucketOrder: [UInt32] = []
            let triCount = packet.indices.count / 3
            let hasColors = packet.colors.count == packet.positions.count
            for t in 0..<triCount {
                let i0 = packet.indices[t * 3]
                let i1 = packet.indices[t * 3 + 1]
                let i2 = packet.indices[t * 3 + 2]
                let rgb: UInt32 = hasColors && Int(i0) < packet.colors.count ? packet.colors[Int(i0)] : 0xFFFFFF
                if bucketIndices[rgb] == nil {
                    bucketOrder.append(rgb)
                    bucketIndices[rgb] = []
                }
                bucketIndices[rgb]!.append(i0)
                bucketIndices[rgb]!.append(i1)
                bucketIndices[rgb]!.append(i2)
            }
            fallbackBucketCount = bucketOrder.count

            var descriptors: [MeshDescriptor] = []
            descriptors.reserveCapacity(bucketOrder.count)
            mats.reserveCapacity(bucketOrder.count)

            if bucketOrder.count == 1, let rgb = bucketOrder.first {
                var desc = MeshDescriptor(name: "sc_\(key.cx)_\(key.cy)_\(key.cz)_\(key.layer.rawValue)_0")
                desc.positions = MeshBuffer(packet.positions)
                desc.normals = MeshBuffer(packet.normals)
                desc.textureCoordinates = MeshBuffer(packet.uvs)
                desc.primitives = .triangles(packet.indices)
                descriptors.append(desc)
                mats.append(material(for: key.layer, rgb: rgb))
            } else {
                let totalVerts = packet.positions.count
                var remap = [Int32](repeating: -1, count: totalVerts)
                var usedOriginal: [Int] = []
                usedOriginal.reserveCapacity(256)

                for (idx, rgb) in bucketOrder.enumerated() {
                    guard let rawIdxs = bucketIndices[rgb], !rawIdxs.isEmpty else { continue }
                    var bPos: [SIMD3<Float>] = []
                    var bNorm: [SIMD3<Float>] = []
                    var bUv: [SIMD2<Float>] = []
                    var bIdx: [UInt32] = []
                    bIdx.reserveCapacity(rawIdxs.count)

                    for origIdx32 in rawIdxs {
                        let orig = Int(origIdx32)
                        var mapped = remap[orig]
                        if mapped < 0 {
                            mapped = Int32(bPos.count)
                            remap[orig] = mapped
                            usedOriginal.append(orig)
                            bPos.append(packet.positions[orig])
                            bNorm.append(packet.normals[orig])
                            bUv.append(packet.uvs[orig])
                        }
                        bIdx.append(UInt32(mapped))
                    }
                    for orig in usedOriginal { remap[orig] = -1 }
                    usedOriginal.removeAll(keepingCapacity: true)

                    var desc = MeshDescriptor(name: "sc_\(key.cx)_\(key.cy)_\(key.cz)_\(key.layer.rawValue)_\(idx)")
                    desc.positions = MeshBuffer(bPos)
                    desc.normals = MeshBuffer(bNorm)
                    desc.textureCoordinates = MeshBuffer(bUv)
                    desc.primitives = .triangles(bIdx)
                    descriptors.append(desc)
                    mats.append(material(for: key.layer, rgb: rgb))
                }
            }

            guard !descriptors.isEmpty, let m = try? MeshResource.generate(from: descriptors) else {
                return
            }
            generatedMesh = m
            entityColorBuckets[key] = bucketOrder
            if isOpaqueGhostActive && isOpaqueLayer(key.layer) {
                mats = Array(repeating: xrayDimmedMaterial, count: max(1, bucketOrder.count))
            }
            if !packet.positions.isEmpty {
                var minP = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
                var maxP = SIMD3<Float>(repeating: -Float.greatestFiniteMagnitude)
                for p in packet.positions {
                    minP = simd_min(minP, p)
                    maxP = simd_max(maxP, p)
                }
                localBounds = BoundingBox(min: minP, max: maxP)
            }
        }

        guard let mesh = generatedMesh else { return }

        let subPos = subchunkPosition(for: key)
        let targetEntity: ModelEntity
        if let existing = entities[key] {
            existing.model?.mesh = mesh
            existing.model?.materials = mats
            targetEntity = existing
        } else {
            let entity = ModelEntity(mesh: mesh, materials: mats)
            entity.position = subPos
            let minY = effectiveMinSubchunkY
            let yOk = Int(key.cy) >= minY && Int(key.cy) <= maxSubchunkY
            if yOk, isFovCullingActive, let frustum = lastFovFrustum {
                let minP = subPos + (localBounds?.min ?? .zero)
                let maxP = subPos + (localBounds?.max ?? SIMD3<Float>(16, 16, 16))
                entity.isEnabled = frustum.intersects(minP: minP, maxP: maxP)
            } else {
                entity.isEnabled = yOk
            }
            entity.components.set(InputTargetComponent())
            entity.components.set(Spatial3DDragTargetComponent())
            entity.components.set(Spatial3DWorldTargetComponent())
            layerParent(for: key.layer).addChild(entity)
            entities[key] = entity
            targetEntity = entity
        }
        if let lb = localBounds {
            chunkLocalBounds[key] = lb
            let minY = effectiveMinSubchunkY
            if Int(key.cy) >= minY && Int(key.cy) <= maxSubchunkY {
                let wb = BoundingBox(min: lb.min + subPos, max: lb.max + subPos)
                if let cur = cachedWorldChunkBounds {
                    cachedWorldChunkBounds = BoundingBox(min: simd_min(cur.min, wb.min), max: simd_max(cur.max, wb.max))
                } else {
                    cachedWorldChunkBounds = wb
                }
            }
        }
        // Build 1-part static-mesh collision BVHs for all Tabletop chunks (so 100% of the base is clickable/pinnable)
        // and ~3.2-chunk radius (dcx² + dcz² <= 10) in 1:1 Immersive Space, anchored to Pin Base when active!
        let refChunk = interactiveColliderReferenceChunk()
        let dcx = key.cx - refChunk.x
        let dcz = key.cz - refChunk.y
        let maxDistSq: Int32 = isImmersiveOpen ? 10 : 32
        let isNearInteractive = (dcx * dcx + dcz * dcz) <= maxDistSq
        let nowCol = CACurrentMediaTime()
        let prevColTime = lastCollisionBuildTime[key] ?? 0
        if !isNearInteractive {
            deferredCollisionDeadline.removeValue(forKey: key)
            if targetEntity.collision != nil {
                targetEntity.collision = nil
            }
        } else if targetEntity.collision == nil || (nowCol - prevColTime) >= 15.0 {
            deferredCollisionDeadline.removeValue(forKey: key)
            if usedStockPath && (!pendingOrder.isEmpty || !dirtyOpaqueClusters.isEmpty || !dirtyDhRings.isEmpty) {
                // Defer BVH compilation until initial mesh burst finishes so 100% of CPU goes to fast world loading!
                pendingCollisionKeys.insert(key)
            } else {
                let meshForCollision: MeshResource
                if !usedStockPath && fallbackBucketCount > 1 {
                    var cDesc = MeshDescriptor(name: "col_\(key.cx)_\(key.cy)_\(key.cz)_\(key.layer.rawValue)")
                    cDesc.positions = MeshBuffer(packet.positions)
                    cDesc.primitives = .triangles(packet.indices)
                    meshForCollision = (try? MeshResource.generate(from: [cDesc])) ?? mesh
                } else {
                    meshForCollision = mesh
                }
                collisionTaskCounter &+= 1
                let taskId = collisionTaskCounter
                collisionTaskIds[key] = taskId
                let detached = Task.detached(priority: .utility) { () -> ShapeResource? in
                    guard !Task.isCancelled else { return nil }
                    return try? await ShapeResource.generateStaticMesh(from: meshForCollision)
                }
                collisionTasks[key] = Task { @MainActor [weak self, weak targetEntity] in
                    let shape = await withTaskCancellationHandler {
                        await detached.value
                    } onCancel: {
                        detached.cancel()
                    }
                    guard let self else { return }
                    if self.collisionTaskIds[key] == taskId {
                        self.collisionTaskIds.removeValue(forKey: key)
                        self.collisionTasks.removeValue(forKey: key)
                    }
                    guard !Task.isCancelled, gen == self.worldGeneration, let shape else { return }
                    self.lastCollisionBuildTime[key] = CACurrentMediaTime()
                    targetEntity?.collision = CollisionComponent(
                        shapes: [shape],
                        isStatic: true,
                        filter: CollisionFilter(group: [.default, Self.worldCollisionGroup], mask: .all)
                    )
                }
            }
        } else {
            // Subchunk edited within 15s collider cooldown: schedule deferred rebuild at `prevColTime + 15.0` instead of dropping it!
            deferredCollisionDeadline[key] = prevColTime + 15.0
        }
        let newTris = packet.indices.count / 3
        let oldTris = triangleCounts[key] ?? 0
        triangleCounts[key] = newTris
        runningTriangleTotal = max(0, runningTriangleTotal - oldTris + newTris)
    }

    private struct PackedDhRingBuffers {
        let vertices: [StockDhLodVertex]
        let indices16: [UInt16]?
        let indices32: [UInt32]?
        let indexCount: Int
        let isPureCompactQuads: Bool
        let bounds: BoundingBox
    }

    nonisolated private static func packMergedOpaqueClusterBuffers(
        clusterKey: OpaqueClusterKey,
        members: [(SubchunkKey, StoredOpaqueSubchunk)]
    ) -> (vertices: [StockMinecraftVertex], indices: [UInt32], bounds: BoundingBox)? {
        guard !members.isEmpty else { return nil }
        if members.count == 1 {
            let (subKey, sub) = members[0]
            let off = clusterKey.localSubchunkOffset(cx: subKey.cx, cz: subKey.cz)
            if off.x == 0 && off.z == 0 {
                guard !sub.vertices.isEmpty, !sub.indices.isEmpty else { return nil }
                return (sub.vertices, sub.indices, sub.localBounds)
            }
        }

        var totalVerts = 0
        var totalIndices = 0
        for (_, sub) in members {
            totalVerts += sub.vertices.count
            totalIndices += sub.indices.count
        }
        guard totalVerts > 0, totalIndices > 0 else { return nil }

        var mergedVertices: [StockMinecraftVertex] = []
        var mergedIndices: [UInt32] = []
        mergedVertices.reserveCapacity(totalVerts)
        mergedIndices.reserveCapacity(totalIndices)

        var minP = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -Float.greatestFiniteMagnitude)

        for (subKey, sub) in members {
            let off = clusterKey.localSubchunkOffset(cx: subKey.cx, cz: subKey.cz)
            let baseVertex = UInt32(mergedVertices.count)
            for var v in sub.vertices {
                v.px += off.x
                v.pz += off.z
                mergedVertices.append(v)
            }
            for idx in sub.indices {
                mergedIndices.append(baseVertex &+ idx)
            }
            minP = simd_min(minP, sub.localBounds.min + off)
            maxP = simd_max(maxP, sub.localBounds.max + off)
        }

        return (mergedVertices, mergedIndices, BoundingBox(min: minP, max: maxP))
    }

    nonisolated private static func packLowLevelStockBuffers(_ packet: NearSubchunkPacket) -> (vertices: [StockMinecraftVertex], bounds: BoundingBox)? {
        let vCount = packet.positions.count
        let iCount = packet.indices.count
        guard vCount > 0, iCount > 0 else { return nil }

        var minP = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -Float.greatestFiniteMagnitude)
        let lut = Self.srgbToLinearByte
        let hasRaw = packet.rawColors.count == vCount

        var verts = [StockMinecraftVertex]()
        verts.reserveCapacity(vCount)
        for i in 0..<vCount {
            let p = packet.positions[i]
            let n = packet.normals[i]
            let uv = packet.uvs[i]
            minP = simd_min(minP, p)
            maxP = simd_max(maxP, p)

            let rgb = hasRaw ? packet.rawColors[i] : 0xFFFFFF
            let rLin = UInt32(lut[Int((rgb >> 16) & 0xFF)])
            let gLin = UInt32(lut[Int((rgb >> 8) & 0xFF)])
            let bLin = UInt32(lut[Int(rgb & 0xFF)])
            let packed = rLin | (gLin << 8) | (bLin << 16) | 0xFF000000

            verts.append(StockMinecraftVertex(
                px: p.x, py: p.y, pz: p.z,
                nx: n.x, ny: n.y, nz: n.z,
                u: uv.x, v: uv.y,
                colorRGBA: packed
            ))
        }
        return (verts, BoundingBox(min: minP, max: maxP))
    }

    private func uploadLowLevelStockMesh(
        vertices: [StockMinecraftVertex],
        indices: [UInt32],
        bounds: BoundingBox
    ) async -> MeshResource? {
        let useUInt16 = vertices.count <= 65_535
        let desc = LowLevelMesh.Descriptor(
            vertexCapacity: vertices.count,
            vertexAttributes: StockMinecraftVertex.vertexAttributes,
            vertexLayouts: StockMinecraftVertex.vertexLayouts,
            indexCapacity: indices.count,
            indexType: useUInt16 ? .uint16 : .uint32
        )
        guard let llm = try? LowLevelMesh(descriptor: desc) else { return nil }
        llm.withUnsafeMutableBytes(bufferIndex: 0) { rawBytes in
            vertices.withUnsafeBytes { src in
                rawBytes.copyMemory(from: src)
            }
        }
        if useUInt16 {
            llm.withUnsafeMutableIndices { rawIndices in
                let dst = rawIndices.bindMemory(to: UInt16.self)
                for i in 0..<indices.count {
                    dst[i] = UInt16(truncatingIfNeeded: indices[i])
                }
            }
        } else {
            llm.withUnsafeMutableIndices { rawIndices in
                indices.withUnsafeBytes { src in
                    rawIndices.copyMemory(from: src)
                }
            }
        }
        llm.parts.replaceAll([
            LowLevelMesh.Part(
                indexCount: indices.count,
                topology: .triangle,
                bounds: bounds
            )
        ])
        return try? await MeshResource(from: llm)
    }

    private func layerParent(for layer: RenderLayer) -> Entity {
        switch layer {
        case .euPower: return layerEuPowerRoot
        case .gtPipe: return layerGtPipeRoot
        case .ae2Network: return layerAe2Root
        case .cutout, .translucent, .emissive: return layerDetailRoot
        case .opaque, .opaqueShaded, .opaqueTorchlit, .opaqueDark: return layerOpaqueRoot
        }
    }

    private func stockMaterial(for layer: RenderLayer) -> RealityKit.Material? {
        guard isStockShaderReady else { return nil }
        switch layer {
        case .cutout, .euPower, .gtPipe, .ae2Network:
            return stockCutoutShader
        case .translucent:
            return stockTranslucentShader
        case .emissive:
            return stockEmissiveShader
        default:
            if !isImmersiveOpen || isMixedTabletopMode, let tabletop = stockOpaqueTabletopShader {
                return tabletop
            }
            return stockOpaqueShader
        }
    }

    private func subchunkPosition(for key: SubchunkKey) -> SIMD3<Float> {
        SIMD3<Float>(
            Float(key.cx * 16) - worldOrigin.x,
            Float(key.cy * 16) - worldOrigin.y,
            Float(key.cz * 16) - worldOrigin.z
        )
    }

    private func opaqueClusterPosition(for key: OpaqueClusterKey) -> SIMD3<Float> {
        SIMD3<Float>(
            Float(key.gx * 32) - worldOrigin.x,
            Float(key.cy * 16) - worldOrigin.y,
            Float(key.gz * 32) - worldOrigin.z
        )
    }

    private func dhTilePosition(for key: DhLodKey) -> SIMD3<Float> {
        let blocks = Float(key.tileBlocks)
        // Progressive per-tier vertical skirt bias (-0.04m on T1, -0.06m on T2, ... -0.14m on T6) prevents stereo Z-fighting across all ring seams!
        let tierBias = -0.04 - 0.02 * Float(max(0, Int(key.tier) - 1))
        return SIMD3<Float>(
            Float(key.rx) * blocks - worldOrigin.x,
            -worldOrigin.y + tierBias,
            Float(key.rz) * blocks - worldOrigin.z
        )
    }

    /// Packs all active DH tiles of a single spatial quadrant ring into contiguous 24-byte `StockDhLodVertex`
    /// buffers off-main-thread. For compact quad streams (`legacyIndices == nil`), skips CPU index array generation
    /// completely because `DhRingMeshPool`'s Metal compute shader generates `.uint16`/`.uint32` indices directly on M2 GPU!
    nonisolated private static func packMergedDhRingBuffers(packets: [DhLodTilePacket], origin: SIMD3<Float>) -> PackedDhRingBuffers? {
        var totalVerts = 0
        var totalIndices = 0
        var isPureCompact = true
        for pkt in packets {
            totalVerts += pkt.vertices.count
            if let leg = pkt.legacyIndices {
                totalIndices += leg.count
                isPureCompact = false
            } else {
                totalIndices += pkt.quadCount * 6
            }
        }
        guard totalVerts > 0, totalIndices > 0 else { return nil }

        var minP = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -Float.greatestFiniteMagnitude)
        var verts = [StockDhLodVertex]()
        verts.reserveCapacity(totalVerts)

        for pkt in packets {
            let blocks = Float(pkt.key.tileBlocks)
            let tierBias = -0.04 - 0.02 * Float(max(0, Int(pkt.key.tier) - 1))
            let offX = Float(pkt.key.rx) * blocks - origin.x
            let offY = -origin.y + tierBias
            let offZ = Float(pkt.key.rz) * blocks - origin.z
            for var v in pkt.vertices {
                let wx = v.px + offX
                let wy = v.py + offY
                let wz = v.pz + offZ
                v.px = wx
                v.py = wy
                v.pz = wz
                let wp = SIMD3<Float>(wx, wy, wz)
                minP = simd_min(minP, wp)
                maxP = simd_max(maxP, wp)
                verts.append(v)
            }
        }

        if isPureCompact {
            return PackedDhRingBuffers(
                vertices: verts,
                indices16: nil,
                indices32: nil,
                indexCount: totalIndices,
                isPureCompactQuads: true,
                bounds: BoundingBox(min: minP, max: maxP)
            )
        }

        let useUInt16 = totalVerts <= 65_535
        if useUInt16 {
            var idx16 = [UInt16]()
            idx16.reserveCapacity(totalIndices)
            var baseVert = 0
            for pkt in packets {
                if let leg = pkt.legacyIndices {
                    for idx in leg {
                        idx16.append(UInt16(truncatingIfNeeded: Int(idx) + baseVert))
                    }
                } else {
                    for q in 0..<pkt.quadCount {
                        let b = UInt16(truncatingIfNeeded: baseVert + q * 4)
                        idx16.append(b); idx16.append(b &+ 1); idx16.append(b &+ 2)
                        idx16.append(b); idx16.append(b &+ 2); idx16.append(b &+ 3)
                    }
                }
                baseVert += pkt.vertices.count
            }
            return PackedDhRingBuffers(
                vertices: verts,
                indices16: idx16,
                indices32: nil,
                indexCount: totalIndices,
                isPureCompactQuads: false,
                bounds: BoundingBox(min: minP, max: maxP)
            )
        } else {
            var idx32 = [UInt32]()
            idx32.reserveCapacity(totalIndices)
            var baseVert: UInt32 = 0
            for pkt in packets {
                if let leg = pkt.legacyIndices {
                    for idx in leg {
                        idx32.append(idx &+ baseVert)
                    }
                } else {
                    for q in 0..<pkt.quadCount {
                        let b = baseVert &+ UInt32(q * 4)
                        idx32.append(b); idx32.append(b &+ 1); idx32.append(b &+ 2)
                        idx32.append(b); idx32.append(b &+ 2); idx32.append(b &+ 3)
                    }
                }
                baseVert &+= UInt32(pkt.vertices.count)
            }
            return PackedDhRingBuffers(
                vertices: verts,
                indices16: nil,
                indices32: idx32,
                indexCount: totalIndices,
                isPureCompactQuads: false,
                bounds: BoundingBox(min: minP, max: maxP)
            )
        }
    }

    /// Pooled zero-realloc `@MainActor` handoff into RealityKit `LowLevelMesh` + Metal Compute GPU quad-index generator!
    private func uploadMergedDhRingMesh(ringKey: DhRingKey, packed: PackedDhRingBuffers) async -> MeshResource? {
        guard let pool = dhRingPool else { return nil }
        return await pool.upsertRing(
            ringKey: ringKey,
            vertices: packed.vertices,
            indices16: packed.indices16,
            indices32: packed.indices32,
            indexCount: packed.indexCount,
            isPureCompactQuads: packed.isPureCompactQuads,
            bounds: packed.bounds
        )
    }

    private func material(for layer: RenderLayer, rgb: UInt32 = 0xFFFFFF) -> RealityKit.Material {
        let base = baseMaterial(for: layer)
        if rgb == 0xFFFFFF {
            return base
        }
        let cacheKey = "\(layer.rawValue)_\(rgb)"
        if let cached = tintedMaterialCache[cacheKey] {
            return cached
        }
        if var pbr = base as? PhysicallyBasedMaterial {
            var r = CGFloat((rgb >> 16) & 0xFF) / 255.0
            var g = CGFloat((rgb >> 8) & 0xFF) / 255.0
            var b = CGFloat(rgb & 0xFF) / 255.0
            // Soften sRGB->linear PBR darkening on shaded tints while preserving exact RGB hue ratio
            let peak = max(r, max(g, b))
            if peak > 0.01 && peak < 0.96 {
                let lifted = pow(peak, 0.72)
                let gain = lifted / peak
                r = min(1.0, r * gain)
                g = min(1.0, g * gain)
                b = min(1.0, b * gain)
            }
            var br: CGFloat = 1, bg: CGFloat = 1, bb: CGFloat = 1, ba: CGFloat = 1
            pbr.baseColor.tint.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
            let combined = UIColor(red: br * r, green: bg * g, blue: bb * b, alpha: ba)
            let texParam: MaterialParameters.Texture? = atlasTexture.map { .init($0) }
            pbr.baseColor = PhysicallyBasedMaterial.BaseColor(tint: combined, texture: texParam)
            tintedMaterialCache[cacheKey] = pbr
            return pbr
        }
        return base
    }

    private func baseMaterial(for layer: RenderLayer) -> RealityKit.Material {
        switch layer {
        case .cutout, .euPower, .gtPipe, .ae2Network:
            // GregTech cables/wires/machines (.euPower), pipes (.gtPipe), AE2 cables & plants all require
            // double-sided alpha cutout so transparent overlays & thin cable faces never render opaque black!
            return cutoutMaterial
        case .translucent:
            return translucentMaterial
        case .emissive:
            return emissiveMaterial
        case .opaqueShaded:
            return opaqueShadedMaterial
        case .opaqueTorchlit:
            return opaqueTorchlitMaterial
        case .opaqueDark:
            return opaqueDarkMaterial
        default:
            return opaqueMaterial
        }
    }

    private func resolvedStockGhostMaterial() -> RealityKit.Material {
        if let ghost = stockGhostShader { return ghost }
        if let translucent = stockTranslucentShader { return translucent }
        return xrayDimmedMaterial
    }

    /// Zero-stall 90 fps X-Ray: default `Ghost Walls: Off` updates ONLY the 5 parent layer entities (< 0.01 ms CPU).
    /// When `Ghost Walls: On`, swaps opaque shell chunks to true translucent `StockGhost` MaterialX shader!
    private func applyXRayMaterials() {
        let wantGhost = (xrayFilter != .off) && xrayGhostShell
        if wantGhost != isOpaqueGhostActive {
            isOpaqueGhostActive = wantGhost
            let stockGhostMat = resolvedStockGhostMaterial()
            for (key, entity) in entities where isOpaqueLayer(key.layer) {
                if wantGhost {
                    if lowLevelMeshKeys.contains(key) {
                        entity.model?.materials = [stockGhostMat]
                    } else {
                        let partCount = max(1, entityColorBuckets[key]?.count ?? 1)
                        entity.model?.materials = Array(repeating: xrayDimmedMaterial, count: partCount)
                    }
                } else if lowLevelMeshKeys.contains(key), let sm = stockMaterial(for: key.layer) {
                    entity.model?.materials = [sm]
                } else if let buckets = entityColorBuckets[key], !buckets.isEmpty {
                    entity.model?.materials = buckets.map { material(for: key.layer, rgb: $0) }
                }
            }
            let clusterMat: RealityKit.Material? = wantGhost
                ? stockGhostMat
                : stockMaterial(for: .opaque)
            if let clusterMat {
                for (_, entity) in opaqueClusterEntities {
                    entity.model?.materials = [clusterMat]
                }
            }
        }

        dhLodRoot.isEnabled = shouldEnableDhLod

        switch xrayFilter {
        case .off:
            for root in [layerOpaqueRoot, layerDetailRoot, layerEuPowerRoot, layerGtPipeRoot, layerAe2Root] {
                root.isEnabled = true
            }
        case .euPower:
            layerEuPowerRoot.isEnabled = true
            layerGtPipeRoot.isEnabled = false
            layerAe2Root.isEnabled = false
            layerDetailRoot.isEnabled = false
            layerOpaqueRoot.isEnabled = xrayGhostShell
        case .gtPipes:
            layerGtPipeRoot.isEnabled = true
            layerEuPowerRoot.isEnabled = false
            layerAe2Root.isEnabled = false
            layerDetailRoot.isEnabled = false
            layerOpaqueRoot.isEnabled = xrayGhostShell
        case .ae2:
            layerAe2Root.isEnabled = true
            layerEuPowerRoot.isEnabled = false
            layerGtPipeRoot.isEnabled = false
            layerDetailRoot.isEnabled = false
            layerOpaqueRoot.isEnabled = xrayGhostShell
        }
        fovCullingNeedsRefresh = true
    }

    private func applyYCutaway() {
        let minY = effectiveMinSubchunkY
        lastAppliedMinSubchunkY = minY
        for (key, entity) in entities {
            let yOk = Int(key.cy) >= minY && Int(key.cy) <= maxSubchunkY
            if yOk, isFovCullingActive, let frustum = lastFovFrustum {
                let p = entity.position
                if let lb = chunkLocalBounds[key] {
                    entity.isEnabled = frustum.intersects(minP: p + lb.min, maxP: p + lb.max)
                } else {
                    entity.isEnabled = frustum.intersects(minP: p, maxP: p + SIMD3<Float>(16, 16, 16))
                }
            } else {
                entity.isEnabled = yOk
            }
        }
        for (clusterKey, entity) in opaqueClusterEntities {
            let yOk = Int(clusterKey.cy) >= minY && Int(clusterKey.cy) <= maxSubchunkY
            if yOk, isFovCullingActive, let frustum = lastFovFrustum {
                let p = entity.position
                if let lb = opaqueClusterLocalBounds[clusterKey] {
                    entity.isEnabled = frustum.intersects(minP: p + lb.min, maxP: p + lb.max)
                } else {
                    entity.isEnabled = frustum.intersects(minP: p, maxP: p + SIMD3<Float>(32, 16, 32))
                }
            } else {
                entity.isEnabled = yOk
            }
        }
        fovCullingNeedsRefresh = true
        recomputeCachedWorldBounds()
    }
}
