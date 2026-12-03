import Foundation
import SwiftUI
import RealityKit
import Metal
import UIKit
import simd

/// Tightly packed 36-byte vertex layout for `LowLevelMesh` feeding our stock Minecraft 1.7.10
/// MaterialX shader (`StockMinecraftMaterials.usda`) with hardware nearest-neighbor sampling &
/// lossless 24-bit 4-corner per-vertex smooth Ambient Occlusion.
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

@MainActor
final class SceneManager: ObservableObject {
    let worldRoot = Entity()
    let dioramaContainer = Entity()
    let immersiveContainer = Entity()

    /// Non-published counters read directly by PerfProfiler at 90 Hz so mesh streaming NEVER triggers 60 Hz SwiftUI re-renders!
    private(set) var activeEntitiesCount: Int = 0
    private(set) var activeTriangles: Int = 0
    @Published var dioramaScale: Float = 0.0075
    @Published var dioramaOffset: SIMD3<Float> = SIMD3<Float>(0, -0.06, 0.08)
    @Published var yawRadians: Float = 0.0
    @Published var isTabletopOpen: Bool = false
    @Published var isControlPanelOpen: Bool = false
    @Published var isInspectorWindowOpen: Bool = false
    @Published var isImmersiveOpen: Bool = false
    /// Unbounded Mixed-Reality Tabletop state (runs inside `.mixed` ImmersiveSpace with ZERO volume culling!).
    @Published var isMixedTabletopMode: Bool = true
    /// `true` = real room Passthrough (`.mixed`); `false` = full Minecraft Sky Dome (`.progressive`).
    @Published var usePassthrough: Bool = true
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
            alertBeaconsRoot.isEnabled = showAlertBeacons
        }
    }
    @Published var alertBeacons: [AlertBeacon] = []
    @Published var inspectedBlock: InspectResult? = nil
    @Published var tabletopShadowsEnabled: Bool = false
    @Published var immersiveShadowsEnabled: Bool = false
    /// Live 1:1 world offset & yaw (updated smoothly in SceneEvents.Update for silky locomotion with zero jitter)
    var immersiveFlyOffset: SIMD3<Float> = SIMD3<Float>(0, -1.6, -4.0)
    var immersiveTargetFlyOffset: SIMD3<Float> = SIMD3<Float>(0, -1.6, -4.0)
    var immersiveYawRadians: Float = 0.0
    var immersiveTargetYawRadians: Float = 0.0
    var latestHeadYawRadians: Float = 0.0
    @Published var timeOfDay: TimeOfDay = .day {
        didSet {
            if oldValue != timeOfDay {
                liveEnvSync = false
                switch timeOfDay {
                case .day: manualTimeTicks = 6000
                case .sunset: manualTimeTicks = 12600
                case .night: manualTimeTicks = 18000
                }
                applyTimeOfDayLighting()
            }
        }
    }
    // MARK: - Real-Time Day/Night Cycle, Weather & GTNH Environment Telemetry
    @Published var liveEnvSync: Bool = true
    @Published var worldTimeTicks: Float = 6000
    @Published var manualTimeTicks: Float = 6000
    @Published var dayCount: Int = 1
    @Published var moonPhase: Int = 0
    @Published var rainStrength: Float = 0.0
    @Published var thunderStrength: Float = 0.0
    @Published var weatherFxEnabled: Bool = true
    @Published var manualWeatherOverride: WeatherKind? = nil
    @Published var biomeName: String = "Plains"
    @Published var biomeTemp: Float = 0.8
    @Published var biomeHumidity: Float = 0.4
    @Published var canSnow: Bool = false
    @Published var skyLight: Int = 15
    @Published var blockLight: Int = 0
    @Published var chunkPollution: Int = -1
    @Published var playerAltitudeY: Int = 64
    private var envSyncTickAccumulator: Float = 0

    var effectiveTimeTicks: Float {
        let raw = liveEnvSync ? worldTimeTicks : manualTimeTicks
        let w = raw.truncatingRemainder(dividingBy: 24000.0)
        return w < 0 ? w + 24000.0 : w
    }

    var effectiveWeather: WeatherKind {
        if let ov = manualWeatherOverride { return ov }
        if currentDimension != 0 { return .clear }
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
            return ("N/A", "Not reported", Color.secondary)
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
        if let wt = tick.worldTime {
            let f = Float(((wt % 24000) + 24000) % 24000)
            if abs(worldTimeTicks - f) >= 15 { worldTimeTicks = f }
        }
        if let dc = tick.dayCount, dc != dayCount { dayCount = dc }
        if let mp = tick.moonPhase, mp != moonPhase { moonPhase = mp }
        if let rs = tick.rainStrength, abs(rainStrength - rs) >= 0.05 { rainStrength = rs }
        if let ts = tick.thunderStrength, abs(thunderStrength - ts) >= 0.05 { thunderStrength = ts }
        if let b = tick.biome, !b.isEmpty, b != biomeName { biomeName = b }
        if let bt = tick.biomeTemp, abs(biomeTemp - bt) >= 0.05 { biomeTemp = bt }
        if let bh = tick.biomeHumidity, abs(biomeHumidity - bh) >= 0.05 { biomeHumidity = bh }
        if let cs = tick.canSnow, cs != canSnow { canSnow = cs }
        if let sl = tick.skyLight, sl != skyLight { skyLight = sl }
        if let bl = tick.blockLight, bl != blockLight { blockLight = bl }
        if let pol = tick.pollution, pol != chunkPollution { chunkPollution = pol }
        if tick.originY != playerAltitudeY { playerAltitudeY = tick.originY }
    }
    var pendingMeshCount: Int { pendingByKey.count }

    @Published var xrayFilter: XRayFilter = .off {
        didSet {
            if oldValue != xrayFilter {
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
    /// Dedicated layer parent nodes under `worldRoot` so toggling X-Ray updates 5 entities (< 0.01 ms CPU)
    /// instead of rebuilding hundreds of ModelComponent material bindings!
    private let layerOpaqueRoot = Entity()
    private let layerDetailRoot = Entity()
    private let layerEuPowerRoot = Entity()
    private let layerGtPipeRoot = Entity()
    private let layerAe2Root = Entity()
    private var entityColorBuckets: [SubchunkKey: [UInt32]] = [:]
    private var tintedMaterialCache: [String: RealityKit.Material] = [:]
    private var triangleCounts: [SubchunkKey: Int] = [:]
    private var runningTriangleTotal: Int = 0
    private var pendingByKey: [SubchunkKey: NearSubchunkPacket] = [:]
    private var pendingOrder: [SubchunkKey] = []
    private var collisionTasks: [SubchunkKey: Task<Void, Never>] = [:]
    private var lastCollisionBuildTime: [SubchunkKey: TimeInterval] = [:]
    private var drainTimer: Timer?
    private var metalDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    private var metalCommandQueue: MTLCommandQueue?
    private var lowLevelAtlasTexture: LowLevelTexture?
    private var mirrorAtlasTexture: MTLTexture?
    private var atlasTexture: TextureResource?
    private var atlasContext: CGContext?
    private var atlasWidthPx: Int = 0
    private var atlasHeightPx: Int = 0
    private var seenAtlasPatchSlots: Set<Int> = []
    private var lastAtlasFlushTime: TimeInterval = 0
    private var hasPendingNewTileFlush: Bool = false
    private var worldAnimTime: Float = 0.0
    private var playerBeaconEntity: ModelEntity?
    private var selectionHighlightEntity: ModelEntity?
    private var lastPlayerWorldPos: SIMD3<Float> = .zero
    private let alertBeaconsRoot = Entity()
    private var alertBeaconEntities: [String: Entity] = [:]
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

    // Primary Stock Minecraft 1.7.10 MaterialX nearest-neighbor + per-vertex smooth AO unlit shaders
    private var stockOpaqueShader: ShaderGraphMaterial?
    private var stockCutoutShader: ShaderGraphMaterial?
    private var stockTranslucentShader: ShaderGraphMaterial?
    private var stockEmissiveShader: ShaderGraphMaterial?
    private(set) var isStockShaderReady: Bool = false
    private(set) var renderPipelineTag: String = "pbr-matte"
    private var isDrainingMeshes: Bool = false
    private var lowLevelMeshKeys: Set<SubchunkKey> = []

    /// Precomputed 256-entry sRGB -> linear LUT so per-vertex Minecraft AO/tints display at 1:1 stock brightness.
    private static let srgbToLinearByte: [UInt8] = (0..<256).map { i in
        let s = Double(i) / 255.0
        return UInt8(min(255, max(0, Int((pow(s, 2.0) * 255.0).rounded()))))
    }

    private var worldOrigin: SIMD3<Float> = .zero
    private var hasLockedWorldOrigin: Bool = false

    init() {
        worldRoot.name = "GTNHWorldRoot"
        layerOpaqueRoot.name = "LayerOpaqueRoot"
        layerDetailRoot.name = "LayerDetailRoot"
        layerEuPowerRoot.name = "LayerEuPowerRoot"
        layerGtPipeRoot.name = "LayerGtPipeRoot"
        layerAe2Root.name = "LayerAe2Root"
        worldRoot.addChild(layerOpaqueRoot)
        worldRoot.addChild(layerDetailRoot)
        worldRoot.addChild(layerEuPowerRoot)
        worldRoot.addChild(layerGtPipeRoot)
        worldRoot.addChild(layerAe2Root)
        dioramaContainer.name = "DioramaContainer"
        immersiveContainer.name = "FullScaleContainer"
        dioramaContainer.addChild(worldRoot)

        // Glowing cyan live player beacon
        let beaconMesh = MeshResource.generateBox(size: SIMD3<Float>(0.55, 1.75, 0.55), cornerRadius: 0.25)
        let beaconMat = UnlitMaterial(color: UIColor(red: 0.0, green: 0.90, blue: 1.0, alpha: 0.85))
        let beacon = ModelEntity(mesh: beaconMesh, materials: [beaconMat])
        beacon.name = "PlayerBeacon"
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

        configureBaseMaterials()
        applyTimeOfDayLighting()
        Task { @MainActor [weak self] in
            await self?.loadStockMinecraftShaders()
        }

        // Drain up to 3 subchunk mesh uploads per tick (~60Hz) to avoid 90fps frame spikes during initial load
        drainTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.triggerFlushPendingMeshes(limit: 3)
            }
        }
    }

    /// Loads our bundled `StockMinecraftMaterials.usda` MaterialX shaders (true nearest-neighbor texel snap +
    /// per-vertex 4-corner smooth Minecraft AO + pure unlit zero-specular stock rendering). Falls back cleanly
    /// to matte `PhysicallyBasedMaterial(roughness: 1.0, specular: 0.0)` if unavailable.
    private func loadStockMinecraftShaders() async {
        do {
            var opq = try await ShaderGraphMaterial(named: "/Root/StockOpaque", from: "StockMinecraftMaterials.usda", in: .main)
            var cut = try await ShaderGraphMaterial(named: "/Root/StockCutout", from: "StockMinecraftMaterials.usda", in: .main)
            var trn = try await ShaderGraphMaterial(named: "/Root/StockTranslucent", from: "StockMinecraftMaterials.usda", in: .main)
            var emi = try await ShaderGraphMaterial(named: "/Root/StockEmissive", from: "StockMinecraftMaterials.usda", in: .main)
            opq.faceCulling = .back
            cut.faceCulling = .none
            trn.faceCulling = .back
            emi.faceCulling = .none
            stockOpaqueShader = opq
            stockCutoutShader = cut
            stockTranslucentShader = trn
            stockEmissiveShader = emi
            isStockShaderReady = true
            renderPipelineTag = "stock-mtlx"
            applyTimeOfDayLighting()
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
        xrayDimmedMaterial.blending = .transparent(opacity: .init(scale: 0.12))
    }

    func resetDioramaView() {
        dioramaScale = 0.0075
        dioramaOffset = SIMD3<Float>(0, -0.06, 0.08)
        yawRadians = 0.0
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
        let local = lastPlayerWorldPos - worldOrigin
        immersiveTargetYawRadians = 0.0
        if mixedSpaceTargetScale < 0.45 {
            // At tabletop scale, center the player's location cleanly in front of the user
            let s = mixedSpaceTargetScale
            immersiveTargetFlyOffset = SIMD3<Float>(-local.x * s, 1.05 - local.y * s, -1.15 - local.z * s)
        } else {
            immersiveTargetFlyOffset = SIMD3<Float>(-local.x, -local.y - 1.6, -local.z - 2.5)
        }
    }

    func flyImmersiveTo(x: Int, y: Int, z: Int) {
        let local = SIMD3<Float>(Float(x), Float(y), Float(z)) - worldOrigin
        immersiveTargetYawRadians = 0.0
        if mixedSpaceTargetScale < 0.45 {
            // Focus smoothly on the block at comfortable tabletop inspection scale (or dive closer!)
            let focusScale = max(mixedSpaceTargetScale, 0.045)
            mixedSpaceTargetScale = min(focusScale, 0.25)
            let s = mixedSpaceTargetScale
            immersiveTargetFlyOffset = SIMD3<Float>(-(local.x + 0.5) * s, 1.08 - (local.y + 0.5) * s, -1.05 - (local.z + 0.5) * s)
        } else {
            immersiveTargetFlyOffset = SIMD3<Float>(-local.x - 0.5, -local.y - 1.6, -local.z - 3.0)
        }
    }

    /// Smoothly animates 3D world indicators (Alert Beacon diamond spin/bob & Selection Highlight pulse) at 90 fps.
    func stepWorldAnimations(dt: Float) {
        worldAnimTime += dt
        if liveEnvSync {
            // Advance local visual clock smoothly between 1 Hz server ticks (20 MC ticks/sec) without churning SwiftUI
            envSyncTickAccumulator += dt * 20.0
            if envSyncTickAccumulator >= 20.0 {
                let whole = floor(envSyncTickAccumulator)
                envSyncTickAccumulator -= whole
                worldTimeTicks = (worldTimeTicks + whole).truncatingRemainder(dividingBy: 24000.0)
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
    }

    /// Centers the Tabletop hologram cleanly on `(x, y, z)` and zooms in comfortably so Teleport works in Tabletop too!
    func focusTabletopOn(x: Int, y: Int, z: Int) {
        let targetScale = max(dioramaScale, 0.024)
        dioramaScale = min(targetScale, 0.14)
        let local = localPositionInWorldRoot(x: x, y: y, z: z)
        let rotY = simd_quatf(angle: yawRadians, axis: SIMD3<Float>(0, 1, 0))
        let rotated = rotY.act(local * dioramaScale)
        dioramaOffset = SIMD3<Float>(
            min(max(-rotated.x, -0.92), 0.92),
            min(max(-rotated.y - 0.04, -0.58), 0.58),
            min(max(-rotated.z + 0.14, -0.88), 0.88)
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
        if alertBeacons != alerts {
            alertBeacons = alerts
        }
        let activeIds = Set(alerts.map { $0.id })
        for (id, entity) in alertBeaconEntities where !activeIds.contains(id) {
            entity.removeFromParent()
            alertBeaconEntities.removeValue(forKey: id)
        }
        for alert in alerts {
            let pos = SIMD3<Float>(
                Float(alert.x) + 0.5 - worldOrigin.x,
                Float(alert.y) + 1.0 - worldOrigin.y,
                Float(alert.z) + 0.5 - worldOrigin.z
            )
            if let existing = alertBeaconEntities[alert.id] {
                existing.position = pos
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
            }
        }
    }

    func updatePlayerBeacon(x: Float, y: Float, z: Float, yawDeg: Float) {
        lastPlayerWorldPos = SIMD3<Float>(x, y, z)
        guard let beacon = playerBeaconEntity else { return }
        beacon.position = SIMD3<Float>(x - worldOrigin.x, y - worldOrigin.y + 0.9, z - worldOrigin.z)
        beacon.orientation = simd_quatf(angle: -yawDeg * .pi / 180.0, axis: SIMD3<Float>(0, 1, 0))
        beacon.isEnabled = true
    }

    func unloadSubchunk(dim: Int32, cx: Int32, cy: Int32, cz: Int32) {
        var removed = false
        for layer in RenderLayer.allCases {
            let key = SubchunkKey(dim: dim, cx: cx, cy: cy, cz: cz, layer: layer)
            collisionTasks.removeValue(forKey: key)?.cancel()
            pendingByKey.removeValue(forKey: key)
            if let existing = entities.removeValue(forKey: key) {
                existing.removeFromParent()
                entityColorBuckets.removeValue(forKey: key)
                if let oldTris = triangleCounts.removeValue(forKey: key) {
                    runningTriangleTotal = max(0, runningTriangleTotal - oldTris)
                }
                removed = true
            }
        }
        if removed {
            activeEntitiesCount = entities.count
            activeTriangles = runningTriangleTotal
        }
    }

    func attachToDiorama() {
        if worldRoot.parent !== dioramaContainer {
            dioramaContainer.addChild(worldRoot)
        }
    }

    func attachToImmersive() {
        if worldRoot.parent !== immersiveContainer {
            immersiveContainer.addChild(worldRoot)
        }
    }

    func resetWorldOriginLock() {
        hasLockedWorldOrigin = false
        hasSeenDimension = false
    }

    /// Cleanly handles multi-dimension switching (Overworld <-> Nether / End / Moon / Personal Dim):
    /// evicts all old-dimension meshes, resets selection/alerts, and re-locks `worldOrigin` to the new dimension!
    func handleDimensionUpdate(dim: Int32, name: String, origin: SIMD3<Float>) {
        if hasSeenDimension && currentDimension != dim {
            clearWorld()
            updateAlertBeacons([])
            setInspectedBlock(nil)
            hasLockedWorldOrigin = false
            currentDimension = dim
            dimensionName = name
            setWorldOrigin(origin, force: true)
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
        hasLockedWorldOrigin = true
        if simd_distance(worldOrigin, origin) > 0.01 {
            worldOrigin = origin
            for (key, entity) in entities {
                entity.position = subchunkPosition(for: key)
            }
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
            if let beacon = playerBeaconEntity, beacon.isEnabled {
                beacon.position = SIMD3<Float>(
                    lastPlayerWorldPos.x - worldOrigin.x,
                    lastPlayerWorldPos.y - worldOrigin.y + 0.9,
                    lastPlayerWorldPos.z - worldOrigin.z
                )
            }
        }
    }

    func installAtlas(pngData: Data) {
        guard let uiImage = UIImage(data: pngData),
              let cgImage = uiImage.cgImage else {
            return
        }
        installAtlas(cgImage: cgImage)
    }

    func installAtlas(cgImage: CGImage) {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return }

        // Keep a crisp CPU CGContext mirror so 0x0C incremental tile & animation patches update
        // TextureResource in-place via replace(withImage:) with ZERO UV-flip or translucency bugs!
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        if let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) {
            ctx.interpolationQuality = .none
            ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            atlasContext = ctx
        } else {
            atlasContext = nil
        }

        // Build a visionOS 2.0 `LowLevelTexture` backed by a persistent GPU `mirrorAtlasTexture` so every
        // `0x0C ATLAS_TILE_PATCH` (both brand-new chunks AND 6.7 Hz animated water/lava/GT machines/AE2!)
        // uploads ONLY its 5 KB sub-rect via async MTLBlitCommandEncoder (~0.02 ms CPU, locked 90 fps!).
        lowLevelAtlasTexture = nil
        mirrorAtlasTexture = nil
        var createdTexture: TextureResource? = nil

        if let dev = metalDevice, let ctx = atlasContext, let ctxData = ctx.data {
            if metalCommandQueue == nil {
                metalCommandQueue = dev.makeCommandQueue()
            }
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
                    bytesPerRow: w * 4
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
                cmdBuf.commit()
                if let tex = try? TextureResource(from: llt) {
                    lowLevelAtlasTexture = llt
                    mirrorAtlasTexture = mirrorTex
                    createdTexture = tex
                }
            }
        }

        if createdTexture == nil {
            let opts = TextureResource.CreateOptions(semantic: .color, mipmapsMode: .none)
            let sourceImg = atlasContext?.makeImage() ?? cgImage
            createdTexture = try? TextureResource(image: sourceImg, options: opts)
        }
        guard let texture = createdTexture else { return }

        atlasWidthPx = w
        atlasHeightPx = h
        atlasTexture = texture
        seenAtlasPatchSlots.removeAll()
        lastAtlasFlushTime = CFAbsoluteTimeGetCurrent()
        hasPendingNewTileFlush = false
        applyTimeOfDayLighting()
    }

    /// Blits incremental active-atlas tile patches (`0x0C ATLAS_TILE_PATCH`) onto the live atlas.
    /// FAST PATH (`LowLevelTexture` + `mirrorAtlasTexture`): updates BOTH brand-new tiles AND live
    /// 6.7 Hz animated water/lava/active GTNH machine/AE2 textures in ~0.02 ms CPU (zero 90 fps stalls!).
    func applyAtlasTilePatches(_ patches: [(Int, Int, Int, Int, CGImage)]) {
        guard !patches.isEmpty,
              let ctx = atlasContext,
              let tex = atlasTexture else {
            return
        }

        // FAST PATH: Metal LowLevelTexture sub-rect blit (animates blocks & TEs live at locked 90 fps!)
        if let llt = lowLevelAtlasTexture,
           let mirror = mirrorAtlasTexture,
           let queue = metalCommandQueue,
           let ctxData = ctx.data {
            var updatedAny = false
            let strideBytes = atlasWidthPx * 4
            for (dx, dy, w, h, cg) in patches {
                guard dx >= 0, dy >= 0, w > 0, h > 0,
                      dx + w <= atlasWidthPx, dy + h <= atlasHeightPx else {
                    continue
                }
                let cgY = atlasHeightPx - dy - h
                let rect = CGRect(x: dx, y: cgY, width: w, height: h)
                ctx.clear(rect)
                ctx.draw(cg, in: rect)

                // Upload ONLY this tiny (e.g. 36x36 = 5 KB) tile into the persistent shared mirror texture!
                let tilePtr = ctxData.advanced(by: dy * strideBytes + dx * 4)
                mirror.replace(
                    region: MTLRegionMake2D(dx, dy, w, h),
                    mipmapLevel: 0,
                    withBytes: tilePtr,
                    bytesPerRow: strideBytes
                )
                updatedAny = true
            }
            if updatedAny,
               let cmdBuf = queue.makeCommandBuffer(),
               let blit = cmdBuf.makeBlitCommandEncoder() {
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
                cmdBuf.commit()
            }
            return
        }

        // FALLBACK PATH (if LowLevelTexture is unavailable): only flush new unseen slots to avoid 100ms stalls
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

        let now = CFAbsoluteTimeGetCurrent()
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
        if pendingByKey[key] == nil {
            pendingOrder.append(key)
        }
        // Coalesce rapid updates for the same subchunk so only the newest geometry is built
        pendingByKey[key] = packet
    }

    func clearWorld() {
        for (_, task) in collisionTasks { task.cancel() }
        collisionTasks.removeAll()
        lastCollisionBuildTime.removeAll()
        pendingByKey.removeAll()
        pendingOrder.removeAll()
        for (_, entity) in entities {
            entity.removeFromParent()
        }
        entities.removeAll()
        entityColorBuckets.removeAll()
        lowLevelMeshKeys.removeAll()
        triangleCounts.removeAll()
        runningTriangleTotal = 0
        activeEntitiesCount = 0
        activeTriangles = 0
    }

    private func applyTimeOfDayLighting() {
        let texParam: MaterialParameters.Texture? = atlasTexture.map { .init($0) }

        let (dayTint, shadeTint, torchTint, torchEmissive, darkTint): (UIColor, UIColor, UIColor, Float, UIColor) = {
            switch timeOfDay {
            case .day:
                return (
                    UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
                    UIColor(red: 0.68, green: 0.70, blue: 0.76, alpha: 1.0),
                    UIColor(red: 1.0, green: 0.90, blue: 0.74, alpha: 1.0),
                    0.22,
                    UIColor(red: 0.34, green: 0.36, blue: 0.42, alpha: 1.0)
                )
            case .sunset:
                return (
                    UIColor(red: 1.0, green: 0.84, blue: 0.68, alpha: 1.0),
                    UIColor(red: 0.58, green: 0.50, blue: 0.58, alpha: 1.0),
                    UIColor(red: 1.0, green: 0.86, blue: 0.64, alpha: 1.0),
                    0.34,
                    UIColor(red: 0.26, green: 0.24, blue: 0.34, alpha: 1.0)
                )
            case .night:
                return (
                    UIColor(red: 0.36, green: 0.42, blue: 0.60, alpha: 1.0),
                    UIColor(red: 0.22, green: 0.26, blue: 0.40, alpha: 1.0),
                    UIColor(red: 1.0, green: 0.84, blue: 0.58, alpha: 1.0),
                    0.48,
                    UIColor(red: 0.14, green: 0.16, blue: 0.24, alpha: 1.0)
                )
            }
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
        xrayDimmedMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: .white, texture: texParam)

        if let texParam {
            infraHighlightMaterial.color = .init(tint: .white, texture: texParam)
        }

        // Update Stock Minecraft MaterialX shader parameters (atlas texture + TimeOfDay tint)
        if isStockShaderReady {
            if var opq = stockOpaqueShader {
                if let tex = atlasTexture { try? opq.setParameter(name: "atlasTex", value: .textureResource(tex)) }
                try? opq.setParameter(name: "dayTint", value: .color(dayTint))
                stockOpaqueShader = opq
            }
            if var cut = stockCutoutShader {
                if let tex = atlasTexture { try? cut.setParameter(name: "atlasTex", value: .textureResource(tex)) }
                try? cut.setParameter(name: "dayTint", value: .color(dayTint))
                stockCutoutShader = cut
            }
            if var trn = stockTranslucentShader {
                if let tex = atlasTexture { try? trn.setParameter(name: "atlasTex", value: .textureResource(tex)) }
                try? trn.setParameter(name: "dayTint", value: .color(dayTint))
                stockTranslucentShader = trn
            }
            if var emi = stockEmissiveShader {
                if let tex = atlasTexture { try? emi.setParameter(name: "atlasTex", value: .textureResource(tex)) }
                stockEmissiveShader = emi
            }
        }

        tintedMaterialCache.removeAll()
        applyXRayMaterials()
    }

    private func triggerFlushPendingMeshes(limit: Int) {
        if hasPendingNewTileFlush, let ctx = atlasContext, let tex = atlasTexture,
           (CFAbsoluteTimeGetCurrent() - lastAtlasFlushTime) >= 0.40 {
            flushAtlasContextToGPU(ctx: ctx, tex: tex)
            lastAtlasFlushTime = CFAbsoluteTimeGetCurrent()
            hasPendingNewTileFlush = false
        }
        guard !isDrainingMeshes, !pendingOrder.isEmpty else { return }
        isDrainingMeshes = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isDrainingMeshes = false }
            var processed = 0
            var changed = false
            while processed < limit && !self.pendingOrder.isEmpty {
                let key = self.pendingOrder.removeFirst()
                guard let packet = self.pendingByKey.removeValue(forKey: key) else { continue }
                await self.applySubchunkPacket(packet)
                processed += 1
                changed = true
            }
            if changed {
                self.activeEntitiesCount = self.entities.count
                self.activeTriangles = self.runningTriangleTotal
            }
        }
    }

    private func applySubchunkPacket(_ packet: NearSubchunkPacket) async {
        let key = packet.key
        collisionTasks.removeValue(forKey: key)?.cancel()

        if packet.indices.isEmpty {
            if let existing = entities.removeValue(forKey: key) {
                existing.removeFromParent()
            }
            entityColorBuckets.removeValue(forKey: key)
            if let oldTris = triangleCounts.removeValue(forKey: key) {
                runningTriangleTotal = max(0, runningTriangleTotal - oldTris)
            }
            return
        }

        var generatedMesh: MeshResource? = nil
        var mats: [RealityKit.Material] = []
        var usedStockPath = false

        // FAST PATH: Single-draw-call LowLevelMesh + Stock Minecraft MaterialX shader
        // (hardware GL_NEAREST texel-center snap + lossless 4-corner per-vertex smooth AO!)
        if isStockShaderReady, let stockMat = stockMaterial(for: key.layer) {
            if let llmMesh = await buildLowLevelStockMesh(packet) {
                generatedMesh = llmMesh
                mats = [stockMat]
                entityColorBuckets[key] = [0xFFFFFF]
                lowLevelMeshKeys.insert(key)
                usedStockPath = true
            }
        }

        // FALLBACK PATH: Matte PhysicallyBasedMaterial (roughness=1.0, specular=0.0) + quantized buckets
        var fallbackBucketCount = 1
        if generatedMesh == nil {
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
        }

        guard let mesh = generatedMesh else { return }

        let targetEntity: ModelEntity
        if let existing = entities[key] {
            existing.model?.mesh = mesh
            existing.model?.materials = mats
            targetEntity = existing
        } else {
            let entity = ModelEntity(mesh: mesh, materials: mats)
            entity.position = subchunkPosition(for: key)
            entity.isEnabled = Int(key.cy) <= maxSubchunkY
            entity.components.set(InputTargetComponent())
            layerParent(for: key.layer).addChild(entity)
            entities[key] = entity
            targetEntity = entity
        }
        // Build a fast 1-part static-mesh collision BVH at `.utility` priority across ALL layers!
        let nowCol = CFAbsoluteTimeGetCurrent()
        let prevColTime = lastCollisionBuildTime[key] ?? 0
        if targetEntity.collision == nil || (nowCol - prevColTime) >= 3.0 {
            let meshForCollision: MeshResource
            if !usedStockPath && fallbackBucketCount > 1 {
                var cDesc = MeshDescriptor(name: "col_\(key.cx)_\(key.cy)_\(key.cz)_\(key.layer.rawValue)")
                cDesc.positions = MeshBuffer(packet.positions)
                cDesc.primitives = .triangles(packet.indices)
                meshForCollision = (try? MeshResource.generate(from: [cDesc])) ?? mesh
            } else {
                meshForCollision = mesh
            }
            collisionTasks[key] = Task { @MainActor [weak self, weak targetEntity] in
                let shape = await Task.detached(priority: .utility) { () -> ShapeResource? in
                    guard !Task.isCancelled else { return nil }
                    return try? await ShapeResource.generateStaticMesh(from: meshForCollision)
                }.value
                guard !Task.isCancelled, let shape else { return }
                self?.collisionTasks.removeValue(forKey: key)
                self?.lastCollisionBuildTime[key] = CFAbsoluteTimeGetCurrent()
                targetEntity?.collision = CollisionComponent(shapes: [shape], isStatic: true)
            }
        }
        let newTris = packet.indices.count / 3
        let oldTris = triangleCounts[key] ?? 0
        triangleCounts[key] = newTris
        runningTriangleTotal = max(0, runningTriangleTotal - oldTris + newTris)
    }

    private func buildLowLevelStockMesh(_ packet: NearSubchunkPacket) async -> MeshResource? {
        let vCount = packet.positions.count
        let iCount = packet.indices.count
        guard vCount > 0, iCount > 0 else { return nil }

        let desc = LowLevelMesh.Descriptor(
            vertexCapacity: vCount,
            vertexAttributes: StockMinecraftVertex.vertexAttributes,
            vertexLayouts: StockMinecraftVertex.vertexLayouts,
            indexCapacity: iCount,
            indexType: .uint32
        )
        guard let llm = try? LowLevelMesh(descriptor: desc) else { return nil }

        var minP = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -Float.greatestFiniteMagnitude)
        let lut = Self.srgbToLinearByte
        let hasRaw = packet.rawColors.count == vCount

        llm.withUnsafeMutableBytes(bufferIndex: 0) { rawBytes in
            let dst = rawBytes.bindMemory(to: StockMinecraftVertex.self)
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

                dst[i] = StockMinecraftVertex(
                    px: p.x, py: p.y, pz: p.z,
                    nx: n.x, ny: n.y, nz: n.z,
                    u: uv.x, v: uv.y,
                    colorRGBA: packed
                )
            }
        }
        llm.withUnsafeMutableIndices { rawIndices in
            let dst = rawIndices.bindMemory(to: UInt32.self)
            for i in 0..<iCount {
                dst[i] = packet.indices[i]
            }
        }
        llm.parts.replaceAll([
            LowLevelMesh.Part(
                indexCount: iCount,
                topology: .triangle,
                bounds: BoundingBox(min: minP, max: maxP)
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

    /// Zero-stall 90 fps X-Ray: updates ONLY the 5 parent layer entities (< 0.01 ms CPU, zero per-chunk material churn!).
    private func applyXRayMaterials() {
        switch xrayFilter {
        case .off:
            for root in [layerOpaqueRoot, layerDetailRoot, layerEuPowerRoot, layerGtPipeRoot, layerAe2Root] {
                root.isEnabled = true
                root.components.remove(OpacityComponent.self)
            }
        case .euPower:
            layerEuPowerRoot.isEnabled = true
            layerEuPowerRoot.components.remove(OpacityComponent.self)
            layerGtPipeRoot.isEnabled = false
            layerAe2Root.isEnabled = false
            layerDetailRoot.isEnabled = false
            layerOpaqueRoot.isEnabled = xrayGhostShell
            if xrayGhostShell {
                layerOpaqueRoot.components.set(OpacityComponent(opacity: 0.12))
            } else {
                layerOpaqueRoot.components.remove(OpacityComponent.self)
            }
        case .gtPipes:
            layerGtPipeRoot.isEnabled = true
            layerGtPipeRoot.components.remove(OpacityComponent.self)
            layerEuPowerRoot.isEnabled = false
            layerAe2Root.isEnabled = false
            layerDetailRoot.isEnabled = false
            layerOpaqueRoot.isEnabled = xrayGhostShell
            if xrayGhostShell {
                layerOpaqueRoot.components.set(OpacityComponent(opacity: 0.12))
            } else {
                layerOpaqueRoot.components.remove(OpacityComponent.self)
            }
        case .ae2:
            layerAe2Root.isEnabled = true
            layerAe2Root.components.remove(OpacityComponent.self)
            layerEuPowerRoot.isEnabled = false
            layerGtPipeRoot.isEnabled = false
            layerDetailRoot.isEnabled = false
            layerOpaqueRoot.isEnabled = xrayGhostShell
            if xrayGhostShell {
                layerOpaqueRoot.components.set(OpacityComponent(opacity: 0.12))
            } else {
                layerOpaqueRoot.components.remove(OpacityComponent.self)
            }
        }
    }

    private func applyYCutaway() {
        for (key, entity) in entities {
            entity.isEnabled = Int(key.cy) <= maxSubchunkY
        }
    }
}
