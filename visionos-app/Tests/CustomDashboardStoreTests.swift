import XCTest
import SwiftUI
@testable import GTNHVision

@MainActor
final class CustomDashboardStoreTests: XCTestCase {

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

        // Storage Drawer slot 0 & slot 2 exact extraction + fallback when slot 3 doesn't exist
        let rSlot0 = store.resolveReading(for: DashboardWidget(kind: .metricText, label: "S0", source: .multiBlockAggregate(blocks: [drawerSlot0], field: .storageCount, op: .sum)), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rSlot0.primaryText, "500")
        XCTAssertTrue(rSlot0.secondaryText.contains("Coal"))

        let rSlot2 = store.resolveReading(for: DashboardWidget(kind: .metricText, label: "S2", source: .multiBlockAggregate(blocks: [drawerSlot2], field: .storageCount, op: .sum)), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rSlot2.primaryText, "1.5k")
        XCTAssertTrue(rSlot2.secondaryText.contains("Copper"))

        let rMissing = store.resolveReading(for: DashboardWidget(kind: .metricText, label: "S3", source: .multiBlockAggregate(blocks: [drawerMissingSlot], field: .storageCount, op: .sum)), bridge: bridge, sceneManager: sm)
        XCTAssertEqual(rMissing.primaryText, "99") // Falls back cleanly to block-level itemCount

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
}
