import XCTest
import SwiftUI
import UIKit
import simd
@testable import GTNHVision

@MainActor
final class SceneManagerLogicTests: XCTestCase {

    private let persistedKeys = [
        "gtnh.companion.follow",
        "gtnh.companion.headingUp",
        "gtnh.companion.autoYSlice",
        "gtnh.companion.deskTilt",
        "gtnh.companion.crosshairBox",
        "gtnh.companion.crosshairWaila",
        "gtnh.companion.viewLocked",
        "gtnh.dh.distancePreset",
        "gtnh.dh.qualityPreset",
        "gtnh.dh.highQuality",
        "gtnh.dh.fogEnabled",
        "gtnh.hd.hasBaseAnchor",
        "gtnh.hd.baseAnchorDim",
        "gtnh.hd.baseAnchorX",
        "gtnh.hd.baseAnchorY",
        "gtnh.hd.baseAnchorZ",
        "gtnh.hd.anchorToBase",
        "gtnh.nearChunkRadius",
        "gtnh.tabletop.compactUnderground",
        "gtnh.usePassthrough",
        "gtnh.showAlertBeacons",
        "gtnh.tabletopShadows",
        "gtnh.immersiveShadows",
        "gtnh.weatherFxEnabled"
    ]

    private var savedDefaults: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        let ud = UserDefaults.standard
        savedDefaults = [:]
        for key in persistedKeys {
            if let v = ud.object(forKey: key) {
                savedDefaults[key] = v
            }
            ud.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        let ud = UserDefaults.standard
        for key in persistedKeys {
            if let v = savedDefaults[key] {
                ud.set(v, forKey: key)
            } else {
                ud.removeObject(forKey: key)
            }
        }
        super.tearDown()
    }

    // MARK: - 1. Base Anchor & Camera Focus Resolution

    func testBaseAnchorEnableDisableDimensionMatchingAndCameraFocusTarget() {
        let sm = SceneManager()
        sm.handleDimensionUpdate(dim: 0, name: "Overworld", origin: SIMD3<Float>(-200, 64, 100))
        sm.updatePlayerBeacon(x: -240.4, y: 65.2, z: 132.9, yawDeg: 90, lookBlock: nil)

        // Disabled by default -> falls back to caller target
        XCTAssertFalse(sm.isBaseAnchorActiveForCurrentDim)
        let fallback = sm.resolvedCameraFocusTarget(fallbackX: 10, fallbackY: 70, fallbackZ: 20)
        XCTAssertFalse(fallback.useBaseAnchor)
        XCTAssertEqual(fallback.x, 10, accuracy: 0.001)

        // Pin to live player -> floors player coordinates & activates for dim 0
        sm.setBaseAnchorToPlayer()
        XCTAssertTrue(sm.hdAnchorToBase)
        XCTAssertEqual(sm.baseAnchorDim, 0)
        XCTAssertEqual(sm.baseAnchorCoord, SIMD3<Int32>(-241, 65, 132))
        XCTAssertTrue(sm.isBaseAnchorActiveForCurrentDim)

        let pinned = sm.resolvedCameraFocusTarget(fallbackX: 999, fallbackY: 70, fallbackZ: 999)
        XCTAssertTrue(pinned.useBaseAnchor)
        XCTAssertEqual(pinned.x, -241, accuracy: 0.001)
        XCTAssertEqual(pinned.y, 65, accuracy: 0.001)
        XCTAssertEqual(pinned.z, 132, accuracy: 0.001)

        // Switching to Nether (-1) deactivates Overworld anchor without deleting it
        sm.handleDimensionUpdate(dim: -1, name: "Nether", origin: SIMD3<Float>(0, 40, 0))
        XCTAssertFalse(sm.isBaseAnchorActiveForCurrentDim)
        let netherTarget = sm.resolvedCameraFocusTarget(fallbackX: 5, fallbackY: 40, fallbackZ: 6)
        XCTAssertFalse(netherTarget.useBaseAnchor)
        XCTAssertEqual(netherTarget.x, 5, accuracy: 0.001)

        // Switching back to Overworld reactivates the saved anchor; disabling or clearing turns it off
        sm.handleDimensionUpdate(dim: 0, name: "Overworld", origin: SIMD3<Float>(-200, 64, 100))
        XCTAssertTrue(sm.isBaseAnchorActiveForCurrentDim)

        sm.hdAnchorToBase = false
        XCTAssertFalse(sm.isBaseAnchorActiveForCurrentDim)

        sm.setBaseAnchorHere()
        XCTAssertTrue(sm.isBaseAnchorActiveForCurrentDim)
        sm.baseAnchorCoord = nil
        XCTAssertFalse(sm.isBaseAnchorActiveForCurrentDim)
    }

    // MARK: - 2. Coordinate Round-Trips & One-Time World Origin Lock

    func testWorldAndLocalCoordinateRoundTripsAndOriginLocking() {
        let sm = SceneManager()
        sm.resetWorldOriginLock()
        sm.setWorldOrigin(SIMD3<Float>(-240, 64, 132))

        // Second non-forced setWorldOrigin must be ignored once locked
        sm.setWorldOrigin(SIMD3<Float>(500, 80, -500))
        let local = sm.localPositionInWorldRoot(x: -230, y: 70, z: 140)
        XCTAssertEqual(local.x, 10.5, accuracy: 0.001)
        XCTAssertEqual(local.y, 6.5, accuracy: 0.001)
        XCTAssertEqual(local.z, 8.5, accuracy: 0.001)

        let backWorld = sm.worldCoordinates(forWorldRootLocalPoint: local)
        XCTAssertEqual(backWorld.x, -229.5, accuracy: 0.001)
        XCTAssertEqual(backWorld.y, 70.5, accuracy: 0.001)
        XCTAssertEqual(backWorld.z, 140.5, accuracy: 0.001)

        // Forced origin shift updates coordinates
        sm.setWorldOrigin(SIMD3<Float>(100, 50, -50), force: true)
        let shiftedLocal = sm.localPositionInWorldRoot(x: 100, y: 50, z: -50)
        XCTAssertEqual(shiftedLocal.x, 0.5, accuracy: 0.001)
        XCTAssertEqual(shiftedLocal.y, 0.5, accuracy: 0.001)
        XCTAssertEqual(shiftedLocal.z, 0.5, accuracy: 0.001)
    }

    // MARK: - 3. Time, Day-Phase, Clock, Moon & Solar Efficiency

    func testTimeClockDayPhaseMoonAndSolarEfficiencyMath() {
        let sm = SceneManager()
        sm.liveEnvSync = false
        sm.manualWeatherOverride = .clear

        let phases: [(Float, String, String)] = [
            (0, "06:00", "Dawn"),
            (3000, "09:00", "Morning"),
            (6000, "12:00", "Noon"),
            (9500, "15:30", "Afternoon"),
            (12600, "18:36", "Sunset"),
            (14000, "20:00", "Twilight"),
            (18000, "00:00", "Night"),
            (23000, "05:00", "Pre-Dawn")
        ]
        for (ticks, expectedClock, expectedPhase) in phases {
            sm.manualTimeTicks = ticks
            XCTAssertEqual(sm.formattedWorldClock, expectedClock, "ticks=\(ticks)")
            XCTAssertEqual(sm.dayPhaseLabel, expectedPhase, "ticks=\(ticks)")
        }

        // Negative tick wraparound
        sm.manualTimeTicks = -6000
        XCTAssertEqual(sm.effectiveTimeTicks, 18000, accuracy: 0.01)
        XCTAssertEqual(sm.formattedWorldClock, "00:00")

        // Solar efficiency: Noon clear = 100%, Rain = 45%, Storm = 25%, Night = 0%, Nether = 0%
        sm.selectTimePreset(.day)
        XCTAssertFalse(sm.liveEnvSync)
        XCTAssertEqual(sm.manualTimeTicks, 6000)
        XCTAssertEqual(sm.solarEfficiencyPercent, 100)

        sm.manualWeatherOverride = .rain
        XCTAssertEqual(sm.solarEfficiencyPercent, 45)
        sm.manualWeatherOverride = .snow
        XCTAssertEqual(sm.solarEfficiencyPercent, 45)
        sm.manualWeatherOverride = .storm
        XCTAssertEqual(sm.solarEfficiencyPercent, 25)

        sm.selectTimePreset(.night)
        sm.manualWeatherOverride = .clear
        XCTAssertEqual(sm.solarEfficiencyPercent, 0)

        sm.selectTimePreset(.day)
        sm.currentDimension = -1
        XCTAssertEqual(sm.solarEfficiencyPercent, 0)

        // Moon phase modulo wraps cleanly for positive & negative inputs
        sm.moonPhase = 0
        XCTAssertEqual(sm.moonPhaseName, "Full Moon")
        XCTAssertEqual(sm.moonSystemImage, "moonphase.full.moon")
        sm.moonPhase = 4
        XCTAssertEqual(sm.moonPhaseName, "New Moon")
        sm.moonPhase = -1
        XCTAssertEqual(sm.moonPhaseName, "Waxing Gibbous")
    }

    // MARK: - 4. Weather, Rain Hazard, Pollution & Sun Lighting

    func testWeatherRulesPollutionTiersAndComputeSunLighting() {
        let sm = SceneManager()
        sm.currentDimension = 0
        sm.manualWeatherOverride = nil

        sm.rainStrength = 0.0; sm.thunderStrength = 0.0; sm.canSnow = false
        XCTAssertEqual(sm.effectiveWeather, .clear)
        XCTAssertFalse(sm.isRainHazardActive)

        sm.rainStrength = 0.6; sm.canSnow = false
        XCTAssertEqual(sm.effectiveWeather, .rain)
        XCTAssertTrue(sm.isRainHazardActive)

        sm.canSnow = true
        XCTAssertEqual(sm.effectiveWeather, .snow)
        XCTAssertFalse(sm.isRainHazardActive)

        sm.thunderStrength = 0.5
        XCTAssertEqual(sm.effectiveWeather, .storm)
        XCTAssertTrue(sm.isRainHazardActive)

        // Non-Overworld dimensions force clear weather even if a manual override is set (P1-3.7)
        sm.currentDimension = -1
        XCTAssertEqual(sm.effectiveWeather, .clear)
        XCTAssertFalse(sm.isRainHazardActive)
        sm.manualWeatherOverride = .storm
        XCTAssertEqual(sm.effectiveWeather, .clear)
        XCTAssertFalse(sm.isRainHazardActive) // Still false in Nether!

        // Pollution tiers
        sm.chunkPollution = -1
        XCTAssertEqual(sm.pollutionDisplay.valueText, "Disabled")
        sm.chunkPollution = 500
        XCTAssertEqual(sm.pollutionDisplay.tierLabel, "Clean Air")
        XCTAssertEqual(sm.pollutionDisplay.valueText, "500 gibbl")
        sm.chunkPollution = 250_000
        XCTAssertEqual(sm.pollutionDisplay.tierLabel, "Smog Warning")
        XCTAssertEqual(sm.pollutionDisplay.valueText, "250.0k gibbl")
        sm.chunkPollution = 650_000
        XCTAssertEqual(sm.pollutionDisplay.tierLabel, "Poison / Fog")
        sm.chunkPollution = 1_500_000
        XCTAssertEqual(sm.pollutionDisplay.tierLabel, "Acid Rain / Severe")
        XCTAssertEqual(sm.pollutionDisplay.valueText, "1.50M gibbl")

        // Sun lighting intensity: bright clear noon > overcast rain noon > night
        sm.currentDimension = 0
        sm.selectTimePreset(.day)
        sm.manualWeatherOverride = .clear
        let noonClear = sm.computeSunLighting(distance: 100)
        sm.manualWeatherOverride = .rain
        let noonRain = sm.computeSunLighting(distance: 100)
        sm.selectTimePreset(.night)
        sm.manualWeatherOverride = .clear
        let nightClear = sm.computeSunLighting(distance: 100)

        XCTAssertGreaterThan(noonClear.intensity, noonRain.intensity)
        XCTAssertGreaterThan(noonRain.intensity, nightClear.intensity)
        XCTAssertGreaterThan(noonClear.pos.y, 0)
        XCTAssertTrue(noonClear.pos.x.isFinite && noonClear.pos.z.isFinite)
    }

    // MARK: - 5. DH Wire Flags, X-Ray, Alerts & Diorama State

    func testActiveDhWireFlagsXRayAlertMergingAndDioramaControls() {
        let sm = SceneManager()

        // DH wire flags: 0 whenever not immersive, disabled, or .off
        sm.dhDistancePreset = .horizon8k
        sm.dhQualityPreset = .extreme8x8
        XCTAssertEqual(sm.activeDhWireFlags(immersive: false), 0)
        XCTAssertEqual(sm.activeDhWireFlags(immersive: true), (6 & 0x0F) | ((3 & 0x03) << 4))

        sm.dhDistancePreset = .med
        sm.dhQualityPreset = .fast
        XCTAssertEqual(sm.activeDhWireFlags(immersive: true), 2)

        sm.dhDistancePreset = .off
        XCTAssertFalse(sm.dhLodEnabled)
        XCTAssertEqual(sm.activeDhWireFlags(immersive: true), 0)

        // X-Ray filter cycling
        XCTAssertEqual(sm.xrayFilter, .off)
        sm.cycleXRayFilter(); XCTAssertEqual(sm.xrayFilter, .euPower)
        XCTAssertTrue(sm.cachedXrayPipelineTag.hasPrefix("EU Power|"))
        sm.cycleXRayFilter(); XCTAssertEqual(sm.xrayFilter, .gtPipes)
        sm.cycleXRayFilter(); XCTAssertEqual(sm.xrayFilter, .ae2)
        sm.cycleXRayFilter(); XCTAssertEqual(sm.xrayFilter, .off)

        // Alert beacon merging + deduplication + priority
        let gtMaint = AlertBeacon(x: 1, y: 64, z: 2, severity: "maintenance", kind: "maintenance", label: "Boiler", detail: "Wrench")
        let widgetFault = AlertBeacon(x: 5, y: 64, z: 6, severity: "fault", kind: "dashboard_threshold", label: "Diesel Tank", detail: "5% (< 20%)")
        let dupGt = AlertBeacon(x: 1, y: 64, z: 2, severity: "maintenance", kind: "maintenance", label: "Boiler Dup", detail: "Dup")
        sm.updateAlertBeacons([gtMaint])
        sm.updateWidgetAlertBeacons([widgetFault, dupGt])
        XCTAssertEqual(sm.alertBeacons.count, 2)
        XCTAssertEqual(sm.highestSeverityAlert?.label, "Diesel Tank")

        // Clearing widget alerts retains GT alerts
        sm.updateWidgetAlertBeacons([])
        XCTAssertEqual(sm.alertBeacons.count, 1)
        XCTAssertEqual(sm.highestSeverityAlert?.label, "Boiler")

        // Companion Heading-Up off resets yawRadians to 0 (North)
        sm.companionHeadingUp = true
        sm.yawRadians = 1.45
        sm.companionHeadingUp = false
        XCTAssertEqual(sm.yawRadians, 0.0, accuracy: 0.0001)

        // Companion View Lock persists across SceneManager instances
        sm.companionViewLocked = true
        let sm2 = SceneManager()
        XCTAssertTrue(sm2.companionViewLocked)

        // Tabletop footprints & reset
        sm.applyTabletopFootprint(.flatTable)
        XCTAssertFalse(sm.companionDeskTiltEnabled)
        XCTAssertEqual(sm.dioramaScale, 0.0050, accuracy: 0.0001)

        sm.applyTabletopFootprint(.closeInspect)
        XCTAssertTrue(sm.companionDeskTiltEnabled)
        XCTAssertEqual(sm.dioramaScale, 0.0075, accuracy: 0.0001)

        sm.yawRadians = 2.0
        sm.resetDioramaView()
        XCTAssertEqual(sm.yawRadians, 0.0, accuracy: 0.0001)
        XCTAssertTrue(sm.companionFollowPlayer)

        // focusTabletopOn disables player follow and clamps dioramaOffset safely
        sm.focusTabletopOn(x: 99999, y: 200, z: -99999)
        XCTAssertFalse(sm.companionFollowPlayer)
        let base = SceneManager.defaultTabletopWorldOffset
        XCTAssertLessThanOrEqual(abs(sm.dioramaOffset.x - base.x), 0.451)
        XCTAssertLessThanOrEqual(abs(sm.dioramaOffset.y - base.y), 0.251)
        XCTAssertLessThanOrEqual(abs(sm.dioramaOffset.z - base.z), 0.251)
    }

    // MARK: - 6. Regression Tests (Nether/End Weather & Sun, Immersive Snap & Dim Switch, DH Gate, ControlHub Refcount)

    func testNetherEndAndSpaceWeatherAndStaticSunLightingIgnoreManualOverride() {
        let sm = SceneManager()
        sm.rainStrength = 1.0
        sm.thunderStrength = 1.0
        sm.manualWeatherOverride = .storm

        for dim in [Int32(-1), Int32(1), Int32(-28)] {
            sm.currentDimension = dim
            XCTAssertEqual(sm.effectiveWeather, .clear, "dim=\(dim) must ignore manual storm override")
            XCTAssertFalse(sm.isRainHazardActive, "dim=\(dim) must never report rain hazard")

            sm.selectTimePreset(.day)
            let dayLight = sm.computeSunLighting(distance: 100)
            sm.selectTimePreset(.night)
            let nightLight = sm.computeSunLighting(distance: 100)

            XCTAssertEqual(dayLight.intensity, nightLight.intensity, accuracy: 0.001, "dim=\(dim) sun intensity must be static")
            XCTAssertEqual(dayLight.fillIntensity, nightLight.fillIntensity, accuracy: 0.001, "dim=\(dim) fill intensity must be static")
            XCTAssertEqual(dayLight.pos.x, nightLight.pos.x, accuracy: 0.001)
            XCTAssertEqual(dayLight.pos.y, nightLight.pos.y, accuracy: 0.001)
            XCTAssertEqual(dayLight.pos.z, nightLight.pos.z, accuracy: 0.001)
            XCTAssertLessThan(dayLight.intensity, 1500.0, "dim=\(dim) must never flash storm lightning")
        }

        // Personal Dim / Twilight Forest (dim > 1) still retains solar cycling while forcing clear weather
        sm.currentDimension = 7
        XCTAssertEqual(sm.effectiveWeather, .clear)
        sm.selectTimePreset(.day)
        let modDay = sm.computeSunLighting(distance: 100)
        sm.selectTimePreset(.night)
        let modNight = sm.computeSunLighting(distance: 100)
        XCTAssertGreaterThan(modDay.intensity, modNight.intensity)
    }

    func testSnapImmersiveToPlayerBeforeBeaconAfterDimSwitchAndScaleFactor() {
        let sm = SceneManager()
        sm.isImmersiveOpen = true
        sm.isMixedTabletopMode = false
        sm.mixedSpaceScale = 1.0
        sm.mixedSpaceTargetScale = 1.0
        sm.resetWorldOriginLock()
        sm.handleDimensionUpdate(dim: 0, name: "Overworld", origin: SIMD3<Float>(5000, 64, -3000))

        // Before first player beacon: local offset must be .zero (NOT -worldOrigin = (-5000, -64, 3000)!)
        sm.snapImmersiveToPlayer()
        XCTAssertEqual(sm.immersiveTargetFlyOffset.x, 0.0, accuracy: 0.001)
        XCTAssertEqual(sm.immersiveTargetFlyOffset.y, -0.1, accuracy: 0.001)
        XCTAssertEqual(sm.immersiveTargetFlyOffset.z, -2.5, accuracy: 0.001)

        // With player beacon at +10, +2, -4 from origin at intermediate scale 0.5 (>= 0.35 threshold)
        sm.updatePlayerBeacon(x: 5010, y: 66, z: -3004, yawDeg: 45, lookBlock: nil)
        sm.mixedSpaceTargetScale = 0.5
        sm.snapImmersiveToPlayer()
        XCTAssertEqual(sm.immersiveTargetFlyOffset.x, -5.0, accuracy: 0.001)
        XCTAssertEqual(sm.immersiveTargetFlyOffset.y, -1.1, accuracy: 0.001)
        XCTAssertEqual(sm.immersiveTargetFlyOffset.z, -0.5, accuracy: 0.001)

        // Dimension switch while in 1:1 Immersive clears manualWeatherOverride and snaps fly offset + container transform immediately
        sm.manualWeatherOverride = .rain
        sm.mixedSpaceScale = 1.0
        sm.mixedSpaceTargetScale = 1.0
        sm.immersiveYawRadians = 1.2
        sm.immersiveFlyOffset = SIMD3<Float>(999, 50, -888)
        sm.handleDimensionUpdate(dim: -1, name: "Nether", origin: SIMD3<Float>(100, 40, 200))

        XCTAssertNil(sm.manualWeatherOverride)
        XCTAssertEqual(sm.immersiveTargetYawRadians, 0.0, accuracy: 0.001)
        XCTAssertEqual(sm.immersiveYawRadians, 0.0, accuracy: 0.001)
        XCTAssertEqual(sm.immersiveFlyOffset.x, 0.0, accuracy: 0.001)
        XCTAssertEqual(sm.immersiveFlyOffset.y, -0.1, accuracy: 0.001)
        XCTAssertEqual(sm.immersiveFlyOffset.z, -2.5, accuracy: 0.001)
        XCTAssertEqual(sm.immersiveContainer.transform.translation.x, 0.0, accuracy: 0.001)
        XCTAssertEqual(sm.immersiveContainer.transform.translation.z, -2.5, accuracy: 0.001)

        // setBaseAnchorHere uses latestHeadWorldPos at 1:1 scale (>= mixedTabletopScaleThreshold)
        sm.latestHeadWorldPos = SIMD3<Float>(3.2, 1.7, -0.5)
        sm.setBaseAnchorHere()
        // local = (3.2 - 0, 1.7 - (-0.1), -0.5 - (-2.5)) = (3.2, 1.8, 2.0) -> world = (103.2, 41.8, 202.0)
        XCTAssertEqual(sm.baseAnchorCoord, SIMD3<Int32>(103, 41, 202))
    }

    func testShouldEnableDhLodRespectsMixedTabletopAndXRay() {
        let sm = SceneManager()
        sm.dhLodEnabled = true
        sm.xrayFilter = .off

        // Tabletop (not immersive) -> false
        sm.isImmersiveOpen = false
        sm.isMixedTabletopMode = false
        XCTAssertFalse(sm.shouldEnableDhLod)

        // Immersive Mixed Tabletop -> false
        sm.isImmersiveOpen = true
        sm.isMixedTabletopMode = true
        XCTAssertFalse(sm.shouldEnableDhLod)

        // Full 1:1 Immersive -> true
        sm.isMixedTabletopMode = false
        XCTAssertTrue(sm.shouldEnableDhLod)

        // X-Ray active -> false
        sm.xrayFilter = .euPower
        XCTAssertFalse(sm.shouldEnableDhLod)
        sm.xrayFilter = .off
        XCTAssertTrue(sm.shouldEnableDhLod)

        // DH disabled -> false
        sm.dhLodEnabled = false
        XCTAssertFalse(sm.shouldEnableDhLod)
    }

    func testControlHubRefcountingAndOpenRequestFlags() {
        let sm = SceneManager()
        XCTAssertFalse(sm.isCompanionWindowOpen)
        XCTAssertFalse(sm.isControlHubOpenRequested)
        XCTAssertFalse(sm.isTabletopOpenRequested)

        sm.markControlHubOpenRequested()
        XCTAssertTrue(sm.isControlHubOpenRequested)

        // First appear marks open and clears request guard
        sm.controlHubDidAppear()
        XCTAssertTrue(sm.isCompanionWindowOpen)
        XCTAssertFalse(sm.isControlHubOpenRequested)

        // Overlapping 2nd appear (dismiss+reopen race) -> 1st disappear MUST keep open == true
        sm.controlHubDidAppear()
        sm.controlHubDidDisappear()
        XCTAssertTrue(sm.isCompanionWindowOpen)

        // Final disappear closes cleanly; extra disappear clamps at 0
        sm.controlHubDidDisappear()
        XCTAssertFalse(sm.isCompanionWindowOpen)
        sm.controlHubDidDisappear()
        XCTAssertFalse(sm.isCompanionWindowOpen)

        // Tabletop open request clears automatically when Tabletop opens
        sm.markTabletopOpenRequested()
        XCTAssertTrue(sm.isTabletopOpenRequested)
        sm.isTabletopOpen = true
        XCTAssertFalse(sm.isTabletopOpenRequested)
    }

    // MARK: - 7. 2x1x2 Opaque Super-Chunk Floor-Division & WorldRoot Coordinate Parity

    func testOpaqueClusterKey2x1x2FloorDivisionNegativeCoordinatesAndWorldRootParity() {
        // Explicit boundary checks around 0 and negative chunk coordinates
        XCTAssertEqual(OpaqueClusterKey.floorDiv2(-4), -2)
        XCTAssertEqual(OpaqueClusterKey.floorDiv2(-3), -2)
        XCTAssertEqual(OpaqueClusterKey.floorDiv2(-2), -1)
        XCTAssertEqual(OpaqueClusterKey.floorDiv2(-1), -1)
        XCTAssertEqual(OpaqueClusterKey.floorDiv2(0), 0)
        XCTAssertEqual(OpaqueClusterKey.floorDiv2(1), 0)
        XCTAssertEqual(OpaqueClusterKey.floorDiv2(2), 1)
        XCTAssertEqual(OpaqueClusterKey.floorDiv2(3), 1)

        // Sweep a 16x4x16 subchunk volume (-8..7 in X/Z, 0..3 in Y):
        // - Every 2x1x2 cluster must group strictly 4 horizontal subchunks at the SAME Y-slab `cy`
        //   (preserving O(1) single-level `maxSubchunkY` cutaway with zero re-meshing).
        // - `clusterOrigin + localSubchunkOffset + vertexLocalPos` MUST equal `subchunkOrigin + vertexLocalPos`
        //   so VR Tap-to-Inspect raycasts return bit-for-bit identical Minecraft block coordinates!
        let worldOrigin = SIMD3<Float>(-240.0, 64.0, 132.0)
        let sampleVert = SIMD3<Float>(7.25, 11.5, 14.75)
        var membersByCluster: [OpaqueClusterKey: [SubchunkKey]] = [:]

        for cy: Int32 in 0..<4 {
            for cx: Int32 in -8..<8 {
                for cz: Int32 in -8..<8 {
                    let subKey = SubchunkKey(dim: 0, cx: cx, cy: cy, cz: cz, layer: .opaque)
                    let clusterKey = OpaqueClusterKey(subchunkKey: subKey)
                    XCTAssertEqual(clusterKey.cy, cy, "2x1x2 clustering must never merge across Y cutaway slabs")
                    membersByCluster[clusterKey, default: []].append(subKey)

                    let offset = clusterKey.localSubchunkOffset(cx: cx, cz: cz)
                    XCTAssertTrue(offset.x == 0.0 || offset.x == 16.0)
                    XCTAssertEqual(offset.y, 0.0)
                    XCTAssertTrue(offset.z == 0.0 || offset.z == 16.0)

                    let clusterPosInWorldRoot = SIMD3<Float>(
                        Float(clusterKey.gx * 32) - worldOrigin.x,
                        Float(clusterKey.cy * 16) - worldOrigin.y,
                        Float(clusterKey.gz * 32) - worldOrigin.z
                    )
                    let expectedSubPosInWorldRoot = SIMD3<Float>(
                        Float(cx * 16) - worldOrigin.x,
                        Float(cy * 16) - worldOrigin.y,
                        Float(cz * 16) - worldOrigin.z
                    )
                    let mergedVertInWorldRoot = clusterPosInWorldRoot + offset + sampleVert
                    let directVertInWorldRoot = expectedSubPosInWorldRoot + sampleVert

                    XCTAssertEqual(mergedVertInWorldRoot.x, directVertInWorldRoot.x, accuracy: 0.0001)
                    XCTAssertEqual(mergedVertInWorldRoot.y, directVertInWorldRoot.y, accuracy: 0.0001)
                    XCTAssertEqual(mergedVertInWorldRoot.z, directVertInWorldRoot.z, accuracy: 0.0001)
                }
            }
        }

        // 16 * 16 * 4 = 1024 subchunks -> merged into exactly 256 (4x fewer!) 2x1x2 clusters of 4 members each
        XCTAssertEqual(membersByCluster.count, 256)
        for (_, members) in membersByCluster {
            XCTAssertEqual(members.count, 4)
        }
    }
}
