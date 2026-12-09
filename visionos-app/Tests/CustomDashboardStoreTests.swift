import XCTest
import SwiftUI
@testable import GTNHVision

@MainActor
final class CustomDashboardStoreTests: XCTestCase {

    private var savedGtnhDefaults: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        let ud = UserDefaults.standard
        savedGtnhDefaults = [:]
        for (key, value) in ud.dictionaryRepresentation() where key.hasPrefix("gtnh.") {
            savedGtnhDefaults[key] = value
            ud.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        let ud = UserDefaults.standard
        for key in ud.dictionaryRepresentation().keys where key.hasPrefix("gtnh.") {
            ud.removeObject(forKey: key)
        }
        for (key, value) in savedGtnhDefaults {
            ud.set(value, forKey: key)
        }
        super.tearDown()
    }

    private func makeMetric(
        x: Int, y: Int, z: Int,
        name: String = "Block",
        status: String = "Running",
        progress: Float? = nil,
        progressText: String? = nil,
        euStored: String? = nil,
        euCapacity: String? = nil,
        euStoredNum: Double? = nil,
        euCapacityNum: Double? = nil,
        euPercent: Double? = nil,
        euRate: String? = nil,
        euRateNum: Double? = nil,
        fluidName: String? = nil,
        fluidStored: Int64? = nil,
        fluidCapacity: Int64? = nil,
        fluidPercent: Double? = nil,
        itemName: String? = nil,
        itemCount: Int64? = nil,
        itemCapacity: Int64? = nil,
        drawerSlots: [DrawerSlotMetric]? = nil
    ) -> AssignedBlockMetric {
        AssignedBlockMetric(
            x: x, y: y, z: z, name: name, status: status,
            progress: progress, progressText: progressText,
            euStored: euStored, euCapacity: euCapacity,
            euStoredNum: euStoredNum, euCapacityNum: euCapacityNum, euPercent: euPercent,
            euRate: euRate, euRateNum: euRateNum,
            fluidName: fluidName, fluidStored: fluidStored, fluidCapacity: fluidCapacity, fluidPercent: fluidPercent,
            itemName: itemName, itemCount: itemCount, itemCapacity: itemCapacity,
            drawerSlots: drawerSlots
        )
    }

    private func makeInspect(
        x: Int, y: Int, z: Int,
        name: String = "Electric Blast Furnace",
        category: String = "Machine",
        status: String = "Running",
        progress: Float = 0.5,
        progressText: String = "50%",
        euText: String = "512 EU/t",
        wailaImage: String? = nil
    ) -> InspectResult {
        InspectResult(
            x: x, y: y, z: z, meta: 0,
            name: name, mod: "GregTech", category: category,
            status: status, statusColor: "#22C55E",
            progress: progress, progressText: progressText, euText: euText,
            lines: [], items: [],
            wailaImage: wailaImage, wailaImageWidth: nil, wailaImageHeight: nil,
            wailaError: nil, validateId: nil, isValid: true
        )
    }

    // MARK: - 1. All 7 SystemMetricKind Resolutions & StaticText

    func testAllSevenSystemMetricResolutionsAndStaticText() {
        let store = CustomDashboardStore(ephemeral: true)
        let bridge = BridgeClient()
        let sm = bridge.sceneManager

        bridge.tpsDisplay = 19.6
        bridge.msptDisplay = 14.2
        sm.currentDimension = 0
        sm.liveEnvSync = false
        sm.manualTimeTicks = 6000
        sm.dayCount = 12
        sm.manualWeatherOverride = .rain
        sm.rainStrength = 0.8
        sm.biomeName = "Taiga"
        sm.biomeTemp = 0.1
        sm.biomeHumidity = 0.75
        sm.chunkPollution = 300_000
        sm.updateAlertBeacons([
            AlertBeacon(x: 11, y: 64, z: 22, severity: "fault", kind: "powerfail", label: "EBF", detail: "Power")
        ])

        let rTps = store.resolveReading(for: DashboardWidget(kind: .metricText, label: "TPS", source: .systemMetric(.serverTps)), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rTps.primaryText, "19.6 TPS")
        XCTAssertEqual(rTps.progressRatio ?? -1, 19.6 / 20.0, accuracy: 0.01)

        let rMspt = store.resolveReading(for: DashboardWidget(kind: .metricText, label: "MSPT", source: .systemMetric(.serverMspt)), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rMspt.primaryText, "14.2 ms")

        let rAlerts = store.resolveReading(for: DashboardWidget(kind: .statusBadge, label: "Alerts", source: .systemMetric(.alertCount)), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rAlerts.primaryText, "1 Active")
        XCTAssertEqual(rAlerts.secondaryText, "EBF")
        XCTAssertEqual(rAlerts.boundCoords?.x, 11)

        let rTime = store.resolveReading(for: DashboardWidget(kind: .metricText, label: "Time", source: .systemMetric(.worldTime)), bridge: bridge, sceneManager: sm)
        XCTAssertTrue(rTime.primaryText.contains("12:00"))
        XCTAssertTrue(rTime.secondaryText.contains("Day 12"))

        let rWeather = store.resolveReading(for: DashboardWidget(kind: .statusBadge, label: "Weather", source: .systemMetric(.weather)), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rWeather.primaryText, "Rain")
        XCTAssertTrue(rWeather.secondaryText.contains("Rain Hazard"))

        let rBiome = store.resolveReading(for: DashboardWidget(kind: .metricText, label: "Biome", source: .systemMetric(.biome)), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rBiome.primaryText, "Taiga")
        XCTAssertEqual(rBiome.secondaryText, "Cold · 75% Humidity")

        let rPoll = store.resolveReading(for: DashboardWidget(kind: .progressBar, label: "Poll", source: .systemMetric(.chunkPollution)), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rPoll.primaryText, "300.0k gibbl")
        XCTAssertEqual(rPoll.secondaryText, "Smog Warning")
        XCTAssertEqual(rPoll.progressRatio ?? -1, 0.30, accuracy: 0.01)

        let rStatic = store.resolveReading(for: DashboardWidget(kind: .sectionLabel, label: "Fallback", source: .staticText("")), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rStatic.primaryText, "Fallback")
    }

    // MARK: - 2. All 6 BlockFieldExtractor Fields on Single .worldBlock

    func testAllSixBlockFieldExtractorsOnSingleWorldBlock() {
        let store = CustomDashboardStore(ephemeral: true)
        let bridge = BridgeClient()
        let sm = bridge.sceneManager

        store.recordPolledBlockMetrics([
            makeMetric(
                x: 10, y: 64, z: 20, name: "HV Machine", status: "Maintenance Needed",
                progress: 0.65, progressText: "65%",
                euStored: "8.0M", euCapacity: "10.0M", euStoredNum: 8_000_000, euCapacityNum: 10_000_000, euPercent: 80.0,
                euRate: "-512 EU/t", euRateNum: -512,
                fluidName: "Steam", fluidStored: 1_500_000, fluidCapacity: 2_000_000, fluidPercent: 75.0,
                itemName: "Steel Ingot", itemCount: 256, itemCapacity: 1024
            )
        ])

        let fields: [(BlockFieldExtractor, String)] = [
            (.energyCharge, "80.0%"),
            (.energyRate, "-512 EU/t"),
            (.fluidLevel, "75.0%"),
            (.machineProgress, "65%"),
            (.machineStatus, "Maintenance Needed"),
            (.storageCount, "256")
        ]
        for (field, expectedPrimary) in fields {
            let w = DashboardWidget(kind: .metricText, label: field.rawValue, source: .worldBlock(x: 10, y: 64, z: 20, blockName: "Fallback", field: field))
            let r = store.resolveReading(for: w, bridge: bridge, sceneManager: sm)
            XCTAssertEqual(r.primaryText, expectedPrimary, "Field \(field)")
            XCTAssertEqual(r.boundCoords?.x, 10)
        }
    }

    // MARK: - 3. MultiBlockAggregate (All 4 Ops), Drawer Slots & Production Chain

    func testMultiBlockAggregateAllFourOpsDrawerSlotsAndProductionChain() {
        let store = CustomDashboardStore(ephemeral: true)
        let bridge = BridgeClient()
        let sm = bridge.sceneManager

        let b1 = BoundBlockRef(x: 1, y: 64, z: 1, blockName: "Tank A")
        let b2 = BoundBlockRef(x: 2, y: 64, z: 1, blockName: "Tank B")
        let drawerSlot0 = BoundBlockRef(x: 3, y: 64, z: 1, blockName: "Drawer", slot: 0)
        let drawerSlot2 = BoundBlockRef(x: 3, y: 64, z: 1, blockName: "Drawer", slot: 2)
        let drawerMissingSlot = BoundBlockRef(x: 3, y: 64, z: 1, blockName: "Drawer", slot: 3)
        let drawerAutoSlot = BoundBlockRef(x: 3, y: 64, z: 1, blockName: "Drawer", slot: nil)

        store.recordPolledBlockMetrics([
            makeMetric(x: 1, y: 64, z: 1, name: "Tank A", euRateNum: 1000, fluidName: "Oil", fluidStored: 1_000_000, fluidCapacity: 4_000_000, fluidPercent: 25.0),
            makeMetric(x: 2, y: 64, z: 1, name: "Tank B", euRateNum: 3000, fluidName: "Oil", fluidStored: 3_000_000, fluidCapacity: 4_000_000, fluidPercent: 75.0),
            makeMetric(x: 3, y: 64, z: 1, name: "Oak Drawer 2x2", itemName: "Fallback Item", itemCount: 99, itemCapacity: 1000, drawerSlots: [
                DrawerSlotMetric(slot: 0, itemName: "Coal", itemCount: 500, itemCapacity: 2048),
                DrawerSlotMetric(slot: 2, itemName: "Copper", itemCount: 1500, itemCapacity: 2048)
            ])
        ])

        // Verify sum, average, min, max on fluidLevel
        let expectedFluid: [(AggregateOp, String)] = [
            (.sum, "50.0%"),     // 4M / 8M
            (.average, "50.0%"), // (25 + 75) / 2
            (.min, "25.0%"),
            (.max, "75.0%")
        ]
        for (op, expected) in expectedFluid {
            let w = DashboardWidget(kind: .progressBar, label: "Oil", source: .multiBlockAggregate(blocks: [b1, b2], field: .fluidLevel, op: op))
            let r = store.resolveReading(for: w, bridge: bridge, sceneManager: sm)
            XCTAssertEqual(r.primaryText, expected, "op=\(op)")
        }

        // Verify sum/avg/min/max on energyRate
        let expectedRates: [(AggregateOp, String)] = [
            (.sum, "+4.0k EU/t"),
            (.average, "+2.0k EU/t"),
            (.min, "+1.0k EU/t"),
            (.max, "+3.0k EU/t")
        ]
        for (op, expected) in expectedRates {
            let w = DashboardWidget(kind: .metricText, label: "Rate", source: .multiBlockAggregate(blocks: [b1, b2], field: .energyRate, op: op))
            XCTAssertEqual(store.resolveReading(for: w, bridge: bridge, sceneManager: sm).primaryText, expected, "op=\(op)")
        }

        // Storage Drawer slot 0 & slot 2 exact extraction, missing explicit slot 3 -> "—", slot: nil -> block-level fallback "99"
        let rSlot0 = store.resolveReading(for: DashboardWidget(kind: .metricText, label: "S0", source: .multiBlockAggregate(blocks: [drawerSlot0], field: .storageCount, op: .sum)), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rSlot0.primaryText, "500")
        XCTAssertTrue(rSlot0.secondaryText.contains("Coal"))

        let rSlot2 = store.resolveReading(for: DashboardWidget(kind: .metricText, label: "S2", source: .multiBlockAggregate(blocks: [drawerSlot2], field: .storageCount, op: .sum)), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rSlot2.primaryText, "1.5k")
        XCTAssertTrue(rSlot2.secondaryText.contains("Copper"))

        let rMissing = store.resolveReading(for: DashboardWidget(kind: .metricText, label: "S3", source: .multiBlockAggregate(blocks: [drawerMissingSlot], field: .storageCount, op: .sum)), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rMissing.primaryText, "—") // Explicit missing slot must never leak block-level itemCount

        let rAuto = store.resolveReading(for: DashboardWidget(kind: .metricText, label: "Auto", source: .multiBlockAggregate(blocks: [drawerAutoSlot], field: .storageCount, op: .sum)), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rAuto.primaryText, "99") // Block-level itemCount fallback applies strictly when slot == nil

        // Empty aggregate returns Unassigned
        let rEmpty = store.resolveReading(for: DashboardWidget(kind: .progressBar, label: "Empty", source: .multiBlockAggregate(blocks: [], field: .fluidLevel, op: .sum)), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rEmpty.primaryText, "Unassigned")

        // Production chain detects bottleneck (< 18%) vs nominal
        let starvingTank = BoundBlockRef(x: 9, y: 64, z: 9, blockName: "Low Tank")
        store.recordPolledBlockMetrics([
            makeMetric(x: 9, y: 64, z: 9, name: "Low Tank", fluidName: "Diesel", fluidStored: 100_000, fluidCapacity: 1_000_000, fluidPercent: 10.0)
        ])
        let chainWidget = DashboardWidget(
            kind: .productionChain,
            label: "Line",
            source: .productionChain(stages: [
                ChainStageBinding(label: "Oil", blocks: [b2], field: .fluidLevel, accent: .cyan),
                ChainStageBinding(label: "Diesel", blocks: [starvingTank], field: .fluidLevel, accent: .amber)
            ])
        )
        let rChain = store.resolveReading(for: chainWidget, bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rChain.primaryText, "Bottleneck: Diesel")
        XCTAssertEqual(rChain.alarmSeverity, .warn)
        XCTAssertEqual(rChain.chainStages?.count, 2)
    }

    // MARK: - 4. Deterministic Rate/Delta & Runway/ETA Calculation

    func testDeterministicRateAndRunwayFillingDrainingAndSteady() {
        let store = CustomDashboardStore(ephemeral: true)
        let bridge = BridgeClient()
        let sm = bridge.sceneManager
        let dash = store.createBlankDashboard(title: "Runway")

        let tankWidget = DashboardWidget(
            kind: .runway,
            label: "Steam Runway",
            source: .worldBlock(x: 50, y: 64, z: 50, blockName: "Tank", field: .fluidLevel)
        )
        store.addWidget(to: dash.id, widget: tankWidget)

        let t0 = Date(timeIntervalSince1970: 1_000_000)

        // Filling: +1000 L/s, 4000 L remaining -> Full in 4s
        store.recordPolledBlockMetrics([
            makeMetric(x: 50, y: 64, z: 50, fluidName: "Steam", fluidStored: 4_000, fluidCapacity: 10_000, fluidPercent: 40.0)
        ], at: t0)
        store.recordPolledBlockMetrics([
            makeMetric(x: 50, y: 64, z: 50, fluidName: "Steam", fluidStored: 6_000, fluidCapacity: 10_000, fluidPercent: 60.0)
        ], at: t0.addingTimeInterval(2.0))
        let filling = store.resolveReading(for: tankWidget, bridge: bridge, sceneManager: sm)
        XCTAssertEqual(filling.rateText, "+1.0k L/s")
        XCTAssertEqual(filling.runwayText, "Full in 4s")
        XCTAssertEqual(filling.primaryText, "Full in 4s")

        // Draining: -500 L/s, 5000 L left -> Empty in 10s
        store.clearLiveCaches()
        store.recordPolledBlockMetrics([
            makeMetric(x: 50, y: 64, z: 50, fluidName: "Steam", fluidStored: 6_000, fluidCapacity: 10_000, fluidPercent: 60.0)
        ], at: t0)
        store.recordPolledBlockMetrics([
            makeMetric(x: 50, y: 64, z: 50, fluidName: "Steam", fluidStored: 5_000, fluidCapacity: 10_000, fluidPercent: 50.0)
        ], at: t0.addingTimeInterval(2.0))
        let draining = store.resolveReading(for: tankWidget, bridge: bridge, sceneManager: sm)
        XCTAssertEqual(draining.rateText, "-500 L/s")
        XCTAssertEqual(draining.runwayText, "Empty in 10s")

        // Steady: 0 L/s
        store.clearLiveCaches()
        store.recordPolledBlockMetrics([
            makeMetric(x: 50, y: 64, z: 50, fluidName: "Steam", fluidStored: 5_000, fluidCapacity: 10_000, fluidPercent: 50.0)
        ], at: t0)
        store.recordPolledBlockMetrics([
            makeMetric(x: 50, y: 64, z: 50, fluidName: "Steam", fluidStored: 5_000, fluidCapacity: 10_000, fluidPercent: 50.0)
        ], at: t0.addingTimeInterval(2.0))
        let steady = store.resolveReading(for: tankWidget, bridge: bridge, sceneManager: sm)
        XCTAssertEqual(steady.rateText, "0 L/s")
        XCTAssertEqual(steady.runwayText, "Steady")
    }

    // MARK: - 5. Threshold Alarms, supportsThresholdPercent Matrix, Beacons & Recent Tray

    func testThresholdMatrixBeaconLifecycleInspectVsThumbnailAndPersistence() {
        // supportsThresholdPercent matrix
        XCTAssertTrue(BlockFieldExtractor.energyCharge.supportsThresholdPercent)
        XCTAssertTrue(BlockFieldExtractor.fluidLevel.supportsThresholdPercent)
        XCTAssertTrue(BlockFieldExtractor.machineProgress.supportsThresholdPercent)
        XCTAssertTrue(BlockFieldExtractor.storageCount.supportsThresholdPercent)
        XCTAssertFalse(BlockFieldExtractor.energyRate.supportsThresholdPercent)
        XCTAssertFalse(BlockFieldExtractor.machineStatus.supportsThresholdPercent)

        XCTAssertFalse(DashboardDataSource.systemMetric(.serverTps).supportsThresholdPercent)
        XCTAssertFalse(DashboardDataSource.staticText("hi").supportsThresholdPercent)
        XCTAssertFalse(DashboardDataSource.wailaSnapshot(x: 0, y: 0, z: 0, blockName: "X").supportsThresholdPercent)
        XCTAssertFalse(DashboardDataSource.productionChain(stages: []).supportsThresholdPercent)
        XCTAssertTrue(DashboardDataSource.worldBlock(x: 0, y: 0, z: 0, blockName: "X", field: .fluidLevel).supportsThresholdPercent)
        XCTAssertFalse(DashboardDataSource.worldBlock(x: 0, y: 0, z: 0, blockName: "X", field: .energyRate).supportsThresholdPercent)

        // evaluateThreshold comparator boundaries
        let belowWarn = DashboardThresholdRule(comparator: .below, thresholdPercent: 25, severity: .warn, spawn3DBeacon: true)
        XCTAssertEqual(CustomDashboardStore.evaluateThreshold(percent: 24.9, rule: belowWarn), .warn)
        XCTAssertNil(CustomDashboardStore.evaluateThreshold(percent: 25.0, rule: belowWarn))

        let aboveCrit = DashboardThresholdRule(comparator: .above, thresholdPercent: 90, severity: .critical, spawn3DBeacon: true)
        XCTAssertEqual(CustomDashboardStore.evaluateThreshold(percent: 90.1, rule: aboveCrit), .critical)
        XCTAssertNil(CustomDashboardStore.evaluateThreshold(percent: 90.0, rule: aboveCrit))

        // onBeaconsChanged fires on add / update / deleteDashboard / clearLiveCaches (zero zombies!)
        let suiteName = "gtnh.test.dash.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        defer { ud.removePersistentDomain(forName: suiteName) }

        let store = CustomDashboardStore(ephemeral: false, defaults: ud, storageKey: "dash.test")
        var beaconEvents: [[AlertBeacon]] = []
        store.onBeaconsChanged = { beaconEvents.append($0) }

        let dash = store.createBlankDashboard(title: "Alarms")
        let alarmW = DashboardWidget(
            kind: .progressBar, label: "Tank Alarm",
            source: .worldBlock(x: 7, y: 64, z: 8, blockName: "Tank", field: .fluidLevel),
            threshold: belowWarn
        )
        store.addWidget(to: dash.id, widget: alarmW)
        store.recordPolledBlockMetrics([
            makeMetric(x: 7, y: 64, z: 8, fluidName: "Oil", fluidStored: 100, fluidCapacity: 1000, fluidPercent: 10.0)
        ])
        XCTAssertEqual(store.triggeredWidgetBeacons.count, 1)
        XCTAssertEqual(beaconEvents.last?.count, 1)

        // Updating widget threshold to non-tripping clears beacon immediately
        var updatedW = alarmW
        updatedW.threshold = DashboardThresholdRule(comparator: .below, thresholdPercent: 5, severity: .warn, spawn3DBeacon: true)
        store.updateWidget(in: dash.id, widget: updatedW)
        XCTAssertTrue(store.triggeredWidgetBeacons.isEmpty)
        XCTAssertEqual(beaconEvents.last?.count, 0)

        // Re-trip and deleteDashboard -> zero zombie beacons
        updatedW.threshold = belowWarn
        store.updateWidget(in: dash.id, widget: updatedW)
        XCTAssertEqual(store.triggeredWidgetBeacons.count, 1)
        store.deleteDashboard(id: dash.id)
        XCTAssertTrue(store.triggeredWidgetBeacons.isEmpty)

        // recordBlockInspect mutates recentInspectedBlocks; recordWailaThumbnailRefresh does NOT!
        store.recordBlockInspect(makeInspect(x: 1, y: 64, z: 1, name: "Super Tank"))
        XCTAssertEqual(store.recentInspectedBlocks.count, 1)
        XCTAssertEqual(store.recentInspectedBlocks.first?.category, .fluid)

        store.recordWailaThumbnailRefresh(makeInspect(x: 99, y: 64, z: 99, name: "Background Thumb"))
        XCTAssertEqual(store.recentInspectedBlocks.count, 1)
        XCTAssertEqual(store.blockSnapshots["99,64,99"]?.name, "Background Thumb")

        // CRUD: moveWidget bounds, toggleWidgetColSpan, renameDashboard, persistence reload
        let persistDash = store.createBlankDashboard(title: "Saved GUI")
        let wA = DashboardWidget(kind: .metricText, label: "A", colSpan: 1, source: .systemMetric(.serverTps))
        let wB = DashboardWidget(kind: .metricText, label: "B", colSpan: 2, source: .systemMetric(.serverMspt))
        store.addWidget(to: persistDash.id, widget: wA)
        store.addWidget(to: persistDash.id, widget: wB)

        // Out-of-bounds move is a safe no-op; valid move swaps
        let beforeIds = store.dashboards.first(where: { $0.id == persistDash.id })!.widgets.map(\.id)
        store.moveWidget(in: persistDash.id, widgetId: wB.id, delta: 10)
        XCTAssertEqual(store.dashboards.first(where: { $0.id == persistDash.id })!.widgets.map(\.id), beforeIds)
        store.moveWidget(in: persistDash.id, widgetId: wB.id, delta: -1)
        XCTAssertEqual(store.dashboards.first(where: { $0.id == persistDash.id })!.widgets[beforeIds.count - 2].id, wB.id)

        store.toggleWidgetColSpan(in: persistDash.id, widgetId: wA.id)
        XCTAssertEqual(store.dashboards.first(where: { $0.id == persistDash.id })!.widgets.first(where: { $0.id == wA.id })?.colSpan, 2)
        store.renameDashboard(id: persistDash.id, title: "   ") // ignored
        XCTAssertEqual(store.dashboards.first(where: { $0.id == persistDash.id })?.title, "Saved GUI")
        store.renameDashboard(id: persistDash.id, title: "Turbine Hall")

        // Reload from isolated UserDefaults
        let reloaded = CustomDashboardStore(ephemeral: false, defaults: ud, storageKey: "dash.test")
        XCTAssertTrue(reloaded.dashboards.contains { $0.id == persistDash.id && $0.title == "Turbine Hall" })
    }

    // MARK: - 6. Regression Tests (SE-0295 Pre-Migration JSON, Corrupt Backup, Unloaded/Other Dim, Per-Widget Beacons)

    func testSE0295PreMigrationJsonDecodeAndDimFiltering() throws {
        // Legacy SE-0295 JSON payloads saved before optional `dim` existed
        let legacySystemJson = Data(#"{"systemMetric":{"_0":"serverTps"}}"#.utf8)
        let legacyStaticJson = Data(#"{"staticText":{"_0":"Factory Floor"}}"#.utf8)
        let legacyWorldJson = Data(#"{"worldBlock":{"x":10,"y":64,"z":20,"blockName":"Legacy LSC","field":"energyCharge"}}"#.utf8)
        let legacyWailaJson = Data(#"{"wailaSnapshot":{"x":11,"y":65,"z":21,"blockName":"Legacy EBF"}}"#.utf8)

        let decoder = JSONDecoder()
        let sys = try decoder.decode(DashboardDataSource.self, from: legacySystemJson)
        XCTAssertEqual(sys, .systemMetric(.serverTps))

        let txt = try decoder.decode(DashboardDataSource.self, from: legacyStaticJson)
        XCTAssertEqual(txt, .staticText("Factory Floor"))

        let wb = try decoder.decode(DashboardDataSource.self, from: legacyWorldJson)
        if case .worldBlock(let x, let y, let z, let name, let field, let dim) = wb {
            XCTAssertEqual(x, 10)
            XCTAssertEqual(y, 64)
            XCTAssertEqual(z, 20)
            XCTAssertEqual(name, "Legacy LSC")
            XCTAssertEqual(field, .energyCharge)
            XCTAssertNil(dim)
        } else {
            return XCTFail("Expected .worldBlock")
        }

        let ws = try decoder.decode(DashboardDataSource.self, from: legacyWailaJson)
        if case .wailaSnapshot(let x, let y, let z, let name, let dim) = ws {
            XCTAssertEqual(x, 11)
            XCTAssertEqual(y, 65)
            XCTAssertEqual(z, 21)
            XCTAssertEqual(name, "Legacy EBF")
            XCTAssertNil(dim)
        } else {
            return XCTFail("Expected .wailaSnapshot")
        }

        // Encoded unlabeled cases must retain SE-0295 `_0` nested key
        let encoder = JSONEncoder()
        let encodedSys = String(data: try encoder.encode(DashboardDataSource.systemMetric(.serverTps)), encoding: .utf8) ?? ""
        XCTAssertTrue(encodedSys.contains("\"_0\""))
        let encodedStatic = String(data: try encoder.encode(DashboardDataSource.staticText("Hi")), encoding: .utf8) ?? ""
        XCTAssertTrue(encodedStatic.contains("\"_0\""))

        // Round-trip with explicit `dim` + verify dimension filtering in `allAssignedBlockCoordsForPoll`
        let netherSource: DashboardDataSource = .worldBlock(x: -50, y: 70, z: 30, blockName: "Nether Pump", field: .fluidLevel, dim: -1)
        let roundTripped = try decoder.decode(DashboardDataSource.self, from: try encoder.encode(netherSource))
        XCTAssertEqual(roundTripped, netherSource)

        let store = CustomDashboardStore(ephemeral: true)
        let dash = store.createBlankDashboard(title: "CrossDim")
        store.addWidget(to: dash.id, widget: DashboardWidget(kind: .metricText, label: "Legacy", source: wb))
        store.addWidget(to: dash.id, widget: DashboardWidget(kind: .metricText, label: "Nether", source: netherSource))
        store.addWidget(to: dash.id, widget: DashboardWidget(kind: .wailaThumbnail, label: "OW Snap", source: .wailaSnapshot(x: 5, y: 64, z: 5, blockName: "OW", dim: 0)))

        let owPoll = store.allAssignedBlockCoordsForPoll(currentDim: 0)
        XCTAssertTrue(owPoll.contains { $0.x == 10 && $0.z == 20 }) // dim == nil included
        XCTAssertTrue(owPoll.contains { $0.x == 5 && $0.z == 5 })   // dim == 0 included
        XCTAssertFalse(owPoll.contains { $0.x == -50 && $0.z == 30 }) // dim == -1 excluded
    }

    func testCorruptPersistenceCreatesBackupWithoutOverwritingOriginalData() {
        let suiteName = "gtnh.test.corrupt.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        defer { ud.removePersistentDomain(forName: suiteName) }

        let key = "dash.corrupt.test"
        let corruptBytes = Data("{not valid dashboard json!!!".utf8)
        ud.set(corruptBytes, forKey: key)

        let store = CustomDashboardStore(ephemeral: false, defaults: ud, storageKey: key)
        XCTAssertFalse(store.dashboards.isEmpty)
        XCTAssertEqual(ud.data(forKey: "\(key).corruptBackup"), corruptBytes)
        XCTAssertEqual(ud.data(forKey: key), corruptBytes, "Corrupt storageKey must not be overwritten during init()")
    }

    func testUnloadedAndOtherDimMetricsReturnNilWithoutFalseBeaconsWhilePreservingLegitZero() {
        let store = CustomDashboardStore(ephemeral: true)
        let bridge = BridgeClient()
        let sm = bridge.sceneManager
        let dash = store.createBlankDashboard(title: "Unloaded Guard")

        let rule = DashboardThresholdRule(comparator: .below, thresholdPercent: 20, severity: .critical, spawn3DBeacon: true)
        let tankWidget = DashboardWidget(
            kind: .progressBar,
            label: "Diesel Tank",
            source: .worldBlock(x: 100, y: 64, z: 100, blockName: "Tank", field: .fluidLevel),
            threshold: rule
        )
        let graphWidget = DashboardWidget(
            kind: .graph,
            label: "Diesel Graph",
            source: .worldBlock(x: 100, y: 64, z: 100, blockName: "Tank", field: .fluidLevel)
        )
        let itemWidget = DashboardWidget(
            kind: .metricText,
            label: "Empty Barrel",
            source: .worldBlock(x: 101, y: 64, z: 101, blockName: "Barrel", field: .storageCount)
        )
        let progWidget = DashboardWidget(
            kind: .progressBar,
            label: "Idle EBF",
            source: .worldBlock(x: 102, y: 64, z: 102, blockName: "EBF", field: .machineProgress)
        )
        store.addWidget(to: dash.id, widget: tankWidget)
        store.addWidget(to: dash.id, widget: graphWidget)
        store.addWidget(to: dash.id, widget: itemWidget)
        store.addWidget(to: dash.id, widget: progWidget)

        // 1. Unloaded / Other Dim -> nil sample, "—", status in secondaryText, zero graph spike, zero false beacons
        for unavailStatus in ["Unloaded", "Other Dim"] {
            store.recordPolledBlockMetrics([
                makeMetric(x: 100, y: 64, z: 100, name: "Tank", status: unavailStatus, fluidStored: 0, fluidCapacity: 10_000, fluidPercent: 0.0)
            ])
            let r = store.resolveReading(for: tankWidget, bridge: bridge, sceneManager: sm)
            XCTAssertEqual(r.primaryText, "—")
            XCTAssertEqual(r.secondaryText, unavailStatus)
            XCTAssertNil(r.progressRatio)
            XCTAssertNil(r.alarmSeverity)
            XCTAssertNil(store.histories[graphWidget.id])
            XCTAssertTrue(store.triggeredWidgetBeacons.isEmpty)
        }

        // 2. Legitimate zero values MUST still render & evaluate thresholds accurately
        store.recordPolledBlockMetrics([
            makeMetric(x: 100, y: 64, z: 100, name: "Tank", status: "Idle", fluidName: "Diesel", fluidStored: 0, fluidCapacity: 10_000, fluidPercent: 0.0),
            makeMetric(x: 101, y: 64, z: 101, name: "Barrel", status: "Idle", itemName: "Steel", itemCount: 0, itemCapacity: 4096),
            makeMetric(x: 102, y: 64, z: 102, name: "EBF", status: "Idle", progress: 0.0)
        ])
        let legitTank = store.resolveReading(for: tankWidget, bridge: bridge, sceneManager: sm)
        XCTAssertEqual(legitTank.primaryText, "0.0%")
        XCTAssertEqual(legitTank.progressRatio ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(legitTank.alarmSeverity, .critical)
        XCTAssertEqual(store.triggeredWidgetBeacons.count, 1)
        XCTAssertEqual(store.histories[graphWidget.id]?.last, 0.0)

        let legitBarrel = store.resolveReading(for: itemWidget, bridge: bridge, sceneManager: sm)
        XCTAssertEqual(legitBarrel.primaryText, "0")

        let legitProg = store.resolveReading(for: progWidget, bridge: bridge, sceneManager: sm)
        XCTAssertEqual(legitProg.primaryText, "0%")
        XCTAssertEqual(legitProg.progressRatio ?? -1, 0.0, accuracy: 0.001)
    }

    func testPerWidgetUniqueAlertBeaconIdsSyncDimensionStatusColorsAndValidateSnapshotGuard() {
        let store = CustomDashboardStore(ephemeral: true)
        let bridge = BridgeClient()
        let sm = bridge.sceneManager
        let dash = store.createBlankDashboard(title: "Multi Beacons")

        let rule = DashboardThresholdRule(comparator: .below, thresholdPercent: 30, severity: .warn, spawn3DBeacon: true)
        let w1 = DashboardWidget(
            kind: .progressBar, label: "Tank A",
            source: .worldBlock(x: 7, y: 64, z: 8, blockName: "Tank", field: .fluidLevel),
            threshold: rule
        )
        let w2 = DashboardWidget(
            kind: .progressBar, label: "Tank B",
            source: .worldBlock(x: 7, y: 64, z: 8, blockName: "Tank", field: .energyCharge),
            threshold: rule
        )
        store.addWidget(to: dash.id, widget: w1)
        store.addWidget(to: dash.id, widget: w2)

        store.syncObservedDimension(0)
        store.recordPolledBlockMetrics([
            makeMetric(
                x: 7, y: 64, z: 8, name: "Hybrid Block", status: "Running",
                euStored: "1M", euCapacity: "10M", euStoredNum: 1_000_000, euCapacityNum: 10_000_000, euPercent: 10.0,
                euRateNum: 0.0,
                fluidName: "Oil", fluidStored: 100, fluidCapacity: 1000, fluidPercent: 10.0
            )
        ])

        XCTAssertEqual(store.triggeredWidgetBeacons.count, 2)
        let ids = Set(store.triggeredWidgetBeacons.map(\.id))
        XCTAssertEqual(ids.count, 2, "Two widgets on the same coordinate must produce unique AlertBeacon IDs")
        XCTAssertTrue(store.triggeredWidgetBeacons.contains { $0.kind == "dashboard_threshold:\(w1.id.uuidString)" })
        XCTAssertTrue(store.triggeredWidgetBeacons.contains { $0.kind == "dashboard_threshold:\(w2.id.uuidString)" })

        // Explicit 0 EU/t rate renders cleanly as "0 EU/s" / "Steady"
        let euReading = store.resolveReading(for: w2, bridge: bridge, sceneManager: sm)
        XCTAssertEqual(euReading.rateText, "0 EU/s")
        XCTAssertEqual(euReading.runwayText, "Steady")

        // syncObservedDimension clears live caches & beacons even when no dashboard UI polls recordTelemetry
        store.syncObservedDimension(-1)
        XCTAssertTrue(store.polledBlockMetrics.isEmpty)
        XCTAssertTrue(store.triggeredWidgetBeacons.isEmpty)

        // Status color mapping
        XCTAssertEqual(CustomDashboardStore.statusColor(for: "Power Loss"), Color.red)
        XCTAssertEqual(CustomDashboardStore.statusColor(for: "Fault"), Color.red)
        XCTAssertEqual(CustomDashboardStore.statusColor(for: "Active"), Color.green)
        XCTAssertEqual(CustomDashboardStore.statusColor(for: "Charging"), Color.green)

        // recordWailaThumbnailRefresh with category == "validate" must NOT overwrite existing rich snapshot
        store.recordBlockInspect(makeInspect(x: 42, y: 64, z: 42, name: "LSC Rich", category: "Power", status: "Charging"))
        store.recordWailaThumbnailRefresh(makeInspect(x: 42, y: 64, z: 42, name: "Validate Stub", category: "validate", status: "OK"))
        XCTAssertEqual(store.blockSnapshots["42,64,42"]?.name, "LSC Rich")
        XCTAssertEqual(store.blockSnapshots["42,64,42"]?.category, "Power")
    }

    // MARK: - 7. Wave 3 Deep GTNH Mod Adapters & 1-Tap Starter Blueprints

    func testWave3DeepModAdaptersSparklineRunwayAndExtraLabel() {
        let store = CustomDashboardStore(ephemeral: true)
        let bridge = BridgeClient()
        let sm = bridge.sceneManager
        let dash = store.createBlankDashboard(title: "Wave 3 Mods")

        let manaGraph = DashboardWidget(
            kind: .graph, label: "Mana Pool",
            source: .worldBlock(x: 1, y: 64, z: 1, blockName: "Mana Pool", field: .energyCharge)
        )
        let manaRunway = DashboardWidget(
            kind: .runway, label: "Mana ETA",
            source: .worldBlock(x: 1, y: 64, z: 1, blockName: "Mana Pool", field: .energyCharge)
        )
        let jarBar = DashboardWidget(
            kind: .progressBar, label: "Ordo Jar",
            source: .worldBlock(x: 2, y: 64, z: 1, blockName: "Warded Jar", field: .fluidLevel),
            threshold: DashboardThresholdRule(comparator: .below, thresholdPercent: 80.0, severity: .warn, spawn3DBeacon: true)
        )
        let cropBar = DashboardWidget(
            kind: .progressBar, label: "Stickreed",
            source: .worldBlock(x: 3, y: 64, z: 1, blockName: "Crop", field: .machineProgress)
        )
        let ae2Metric = DashboardWidget(
            kind: .metricText, label: "AE2 Certus",
            source: .worldBlock(x: 4, y: 64, z: 1, blockName: "ME Level Emitter", field: .storageCount)
        )
        let ncHeatBar = DashboardWidget(
            kind: .progressBar, label: "Reactor Heat",
            source: .worldBlock(x: 5, y: 64, z: 1, blockName: "Advanced Info Panel", field: .energyCharge),
            threshold: DashboardThresholdRule(comparator: .above, thresholdPercent: 85.0, severity: .critical, spawn3DBeacon: true)
        )
        for w in [manaGraph, manaRunway, jarBar, cropBar, ae2Metric, ncHeatBar] {
            store.addWidget(to: dash.id, widget: w)
        }

        let t0 = Date(timeIntervalSince1970: 2_000_000)
        store.recordPolledBlockMetrics([
            AssignedBlockMetric(
                x: 1, y: 64, z: 1, name: "Mana Pool", status: "Filling",
                progress: nil, progressText: nil,
                euStored: nil, euCapacity: nil, euStoredNum: nil, euCapacityNum: nil, euPercent: nil,
                euRate: nil, euRateNum: nil,
                fluidName: nil, fluidStored: nil, fluidCapacity: nil, fluidPercent: nil,
                itemName: nil, itemCount: nil, itemCapacity: nil, drawerSlots: nil,
                modKind: "botania_mana", extraLabel: nil, customStoredNum: 500_000, customCapacityNum: 1_000_000
            )
        ], at: t0)

        store.recordPolledBlockMetrics([
            AssignedBlockMetric(
                x: 1, y: 64, z: 1, name: "Mana Pool", status: "Filling",
                progress: nil, progressText: nil,
                euStored: nil, euCapacity: nil, euStoredNum: nil, euCapacityNum: nil, euPercent: nil,
                euRate: nil, euRateNum: nil,
                fluidName: nil, fluidStored: nil, fluidCapacity: nil, fluidPercent: nil,
                itemName: nil, itemCount: nil, itemCapacity: nil, drawerSlots: nil,
                modKind: "botania_mana", extraLabel: nil, customStoredNum: 600_000, customCapacityNum: 1_000_000
            ),
            AssignedBlockMetric(
                x: 2, y: 64, z: 1, name: "Warded Jar", status: "48/64",
                progress: nil, progressText: nil,
                euStored: nil, euCapacity: nil, euStoredNum: nil, euCapacityNum: nil, euPercent: nil,
                euRate: nil, euRateNum: nil,
                fluidName: nil, fluidStored: nil, fluidCapacity: nil, fluidPercent: nil,
                itemName: nil, itemCount: nil, itemCapacity: nil, drawerSlots: nil,
                modKind: "thaumcraft_jar", extraLabel: "Ordo · 48/64", customStoredNum: 48, customCapacityNum: 64
            ),
            AssignedBlockMetric(
                x: 3, y: 64, z: 1, name: "Stickreed Crop", status: "Growing",
                progress: 0.75, progressText: nil,
                euStored: nil, euCapacity: nil, euStoredNum: nil, euCapacityNum: nil, euPercent: nil,
                euRate: nil, euRateNum: nil,
                fluidName: nil, fluidStored: nil, fluidCapacity: nil, fluidPercent: nil,
                itemName: nil, itemCount: nil, itemCapacity: nil, drawerSlots: nil,
                modKind: "cropsnh", extraLabel: "G:21 Ga:31 Re:0", customStoredNum: 75, customCapacityNum: nil
            ),
            AssignedBlockMetric(
                x: 4, y: 64, z: 1, name: "ME Level Emitter", status: "Emitting",
                progress: nil, progressText: nil,
                euStored: nil, euCapacity: nil, euStoredNum: nil, euCapacityNum: nil, euPercent: nil,
                euRate: nil, euRateNum: nil,
                fluidName: nil, fluidStored: nil, fluidCapacity: nil, fluidPercent: nil,
                itemName: nil, itemCount: nil, itemCapacity: nil, drawerSlots: nil,
                modKind: "ae2_emitter", extraLabel: "Emit >= 10k", customStoredNum: 12_500, customCapacityNum: 10_000
            ),
            AssignedBlockMetric(
                x: 5, y: 64, z: 1, name: "Advanced Info Panel", status: "Hot",
                progress: nil, progressText: nil,
                euStored: nil, euCapacity: nil, euStoredNum: nil, euCapacityNum: nil, euPercent: nil,
                euRate: nil, euRateNum: nil,
                fluidName: nil, fluidStored: nil, fluidCapacity: nil, fluidPercent: nil,
                itemName: nil, itemCount: nil, itemCapacity: nil, drawerSlots: nil,
                modKind: "nuclear_control", extraLabel: "Core Heat · 8800 HU", customStoredNum: 8_800, customCapacityNum: 10_000
            )
        ], at: t0.addingTimeInterval(2.0))

        // 1. Botania Mana Pool: sparkline records customStoredNum, ratio = 0.60, +50k Mana/s -> Full in 8s
        XCTAssertEqual(store.histories[manaGraph.id] ?? [], [500_000, 600_000])
        let rMana = store.resolveReading(for: manaGraph, bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rMana.primaryText, "60.0%")
        XCTAssertEqual(rMana.progressRatio ?? -1, 0.60, accuracy: 0.001)
        XCTAssertTrue(rMana.secondaryText.contains("Mana"))
        let rManaEta = store.resolveReading(for: manaRunway, bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rManaEta.rateText, "+50.0k Mana/s")
        XCTAssertEqual(rManaEta.runwayText, "Full in 8s")
        XCTAssertEqual(rManaEta.primaryText, "Full in 8s")

        // 2. Thaumcraft Warded Jar: 48/64 = 75%, surfaces extraLabel, triggers <80% warn beacon
        let rJar = store.resolveReading(for: jarBar, bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rJar.primaryText, "75.0%")
        XCTAssertEqual(rJar.secondaryText, "Ordo · 48/64")
        XCTAssertEqual(rJar.progressRatio ?? -1, 0.75, accuracy: 0.001)
        XCTAssertEqual(rJar.alarmSeverity, .warn)

        // 3. CropsNH: falls back to metric.progress (0.75) when customCapacityNum is nil, surfaces G/Ga/Re stats
        let rCrop = store.resolveReading(for: cropBar, bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rCrop.primaryText, "75%")
        XCTAssertEqual(rCrop.secondaryText, "G:21 Ga:31 Re:0")
        XCTAssertEqual(rCrop.progressRatio ?? -1, 0.75, accuracy: 0.001)

        // 4. AE2 Emitter: compact count + extraLabel + clamped ratio 1.0
        let rAe2 = store.resolveReading(for: ae2Metric, bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rAe2.primaryText, "12.5k")
        XCTAssertEqual(rAe2.secondaryText, "Emit >= 10k")
        XCTAssertEqual(rAe2.progressRatio ?? -1, 1.0, accuracy: 0.001)

        // 5. Nuclear Control Info Panel: 88% > 85% critical threshold + 3D beacon
        let rNc = store.resolveReading(for: ncHeatBar, bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rNc.primaryText, "88.0%")
        XCTAssertEqual(rNc.secondaryText, "Core Heat · 8800 HU")
        XCTAssertEqual(rNc.alarmSeverity, .critical)
        XCTAssertEqual(store.triggeredWidgetBeacons.count, 2)
    }

    func testWave3StarterBlueprintsValidationAndRecentBlockAutoBinding() {
        let blueprints = CustomDashboardSpec.starterBlueprints
        XCTAssertEqual(blueprints.count, 4)
        XCTAssertEqual(Set(blueprints.map(\.title)).count, 4)

        for bp in blueprints {
            XCTAssertFalse(bp.id.isEmpty)
            XCTAssertFalse(bp.title.isEmpty)
            XCTAssertFalse(bp.icon.isEmpty)
            XCTAssertGreaterThanOrEqual(bp.widgets.count, 6, "Blueprint \(bp.title) should be richly populated")
            for w in bp.widgets {
                XCTAssertTrue(w.colSpan == 1 || w.colSpan == 2)
                XCTAssertTrue(w.source.allBoundCoords.isEmpty, "Unbound starter blueprint must not poll bogus (0,0,0) coordinates")
            }
        }

        // Auto-binding from recentInspectedBlocks when user creates a Starter Blueprint in store
        let store = CustomDashboardStore(ephemeral: true)
        store.syncObservedDimension(0)
        store.recordBlockInspect(makeInspect(x: 120, y: 64, z: -40, name: "Lapotronic Supercapacitor", category: "Power"))
        store.recordBlockInspect(makeInspect(x: 125, y: 64, z: -42, name: "Super Tank", category: "Fluid"))

        let powerDash = store.createStarterBlueprint(.mainPowerGrid, defaultDim: 0)
        XCTAssertEqual(store.activeDashboardId, powerDash.id)
        XCTAssertTrue(powerDash.widgets.contains { w in
            w.source.allBoundCoords.contains { $0.x == 120 && $0.y == 64 && $0.z == -40 }
        })

        let petroDash = store.createStarterBlueprint(.petrochemTankLine, defaultDim: 0)
        XCTAssertTrue(petroDash.widgets.contains { w in
            w.source.allBoundCoords.contains { $0.x == 125 && $0.y == 64 && $0.z == -42 }
        })
    }
}
