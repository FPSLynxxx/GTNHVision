import Foundation
import SwiftUI

/// Visual widget types supported in the Apple visionOS HIG Custom Spatial GUI Builder.
enum DashboardWidgetKind: String, CaseIterable, Codable, Identifiable {
    case graph
    case progressBar
    case metricText
    case statusBadge
    case sectionLabel
    case productionChain
    case runway
    case wailaThumbnail

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .graph: return "Live Graph"
        case .progressBar: return "Fill Bar"
        case .metricText: return "Metric Text"
        case .statusBadge: return "Status Pill"
        case .sectionLabel: return "Section Label"
        case .productionChain: return "Production Chain"
        case .runway: return "Runway / ETA"
        case .wailaThumbnail: return "WAILA Snapshot"
        }
    }

    var systemImage: String {
        switch self {
        case .graph: return "chart.xyaxis.line"
        case .progressBar: return "gauge.with.dots.needle.67percent"
        case .metricText: return "textformat.123"
        case .statusBadge: return "checkmark.seal.fill"
        case .sectionLabel: return "text.alignleft"
        case .productionChain: return "point.3.connected.trianglepath.dotted"
        case .runway: return "timer"
        case .wailaThumbnail: return "photo.on.rectangle"
        }
    }

    var defaultColSpan: Int {
        switch self {
        case .graph, .progressBar, .sectionLabel, .productionChain, .wailaThumbnail: return 2
        case .metricText, .statusBadge, .runway: return 1
        }
    }
}

/// Curated Apple visionOS HIG semantic accents (high-contrast over translucent Liquid Glass).
enum DashboardAccent: String, CaseIterable, Codable, Identifiable {
    case cyan
    case emerald
    case amber
    case purple
    case red
    case blue

    var id: String { rawValue }

    var color: Color {
        switch self {
        case .cyan: return Color.cyan
        case .emerald: return Color.green
        case .amber: return Color.orange
        case .purple: return Color.purple
        case .red: return Color.red
        case .blue: return Color.blue
        }
    }
}

/// Global server & environment telemetry metrics (never auto-scans factory power/tanks — those are ALWAYS manually assigned!).
enum SystemMetricKind: String, CaseIterable, Codable, Identifiable {
    case serverTps
    case serverMspt
    case alertCount
    case worldTime
    case weather
    case biome
    case chunkPollution

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .serverTps: return "Server TPS"
        case .serverMspt: return "Server MSPT"
        case .alertCount: return "GT Fault / Maint Alerts"
        case .worldTime: return "World Clock & Solar %"
        case .weather: return "Live Weather & Rain Alert"
        case .biome: return "Biome Temp & Humidity"
        case .chunkPollution: return "GTNH Chunk Pollution (gibbl)"
        }
    }
}

/// Which live attribute to extract from an explicitly user-assigned world block `(x, y, z)`.
enum BlockFieldExtractor: String, CaseIterable, Codable, Identifiable {
    case energyCharge
    case energyRate
    case fluidLevel
    case machineProgress
    case machineStatus
    case storageCount

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .energyCharge: return "EU Storage / Charge %"
        case .energyRate: return "Net EU/t Flow"
        case .fluidLevel: return "Fluid Tank Fill %"
        case .machineProgress: return "Recipe Progress %"
        case .machineStatus: return "Machine Status"
        case .storageCount: return "Stored Item Count"
        }
    }

    /// Whether this block field produces a 0–100% numeric value that can evaluate threshold alarm rules.
    var supportsThresholdPercent: Bool {
        switch self {
        case .energyCharge, .fluidLevel, .machineProgress, .storageCount:
            return true
        case .energyRate, .machineStatus:
            return false
        }
    }

    /// Whether this block field tracks a stored volume/amount that supports delta rate & Runway/ETA estimation.
    var supportsRunway: Bool {
        switch self {
        case .energyCharge, .fluidLevel, .storageCount:
            return true
        case .energyRate, .machineProgress, .machineStatus:
            return false
        }
    }
}

/// Reference to an explicitly user-assigned world block (optionally targeting a specific Storage Drawer slot `0–3` and dimension).
struct BoundBlockRef: Equatable, Codable, Identifiable, Hashable {
    let id: UUID
    var x: Int
    var y: Int
    var z: Int
    var blockName: String
    /// Optional slot index for multi-slot Storage Drawers (`0`–`3`) or multi-tank blocks.
    var slot: Int?
    /// Optional Minecraft dimension ID (`0` Overworld, `-1` Nether, `1` End) so cross-dim blocks aren't polled in the wrong world.
    var dim: Int32?

    init(id: UUID = UUID(), x: Int, y: Int, z: Int, blockName: String, slot: Int? = nil, dim: Int32? = nil) {
        self.id = id
        self.x = x
        self.y = y
        self.z = z
        self.blockName = blockName
        self.slot = slot
        self.dim = dim
    }

    var coordKey: String { "\(x),\(y),\(z)" }
}

enum AggregateOp: String, CaseIterable, Codable, Identifiable {
    case sum
    case average
    case min
    case max

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .sum: return "Total (Sum)"
        case .average: return "Average"
        case .min: return "Minimum"
        case .max: return "Maximum"
        }
    }
}

/// One node in a multi-stage Production Chain Strip widget (e.g., `Oil Berries → Crude Oil → Diesel → Power`).
struct ChainStageBinding: Equatable, Codable, Identifiable {
    let id: UUID
    var label: String
    var blocks: [BoundBlockRef]
    var field: BlockFieldExtractor
    var accent: DashboardAccent

    init(id: UUID = UUID(), label: String, blocks: [BoundBlockRef], field: BlockFieldExtractor, accent: DashboardAccent = .cyan) {
        self.id = id
        self.label = label
        self.blocks = blocks
        self.field = field
        self.accent = accent
    }
}

enum ThresholdComparator: String, CaseIterable, Codable, Identifiable {
    case below
    case above
    var id: String { rawValue }
    var symbol: String { self == .below ? "<" : ">" }
}

enum ThresholdSeverity: String, CaseIterable, Codable, Identifiable {
    case warn
    case critical
    var id: String { rawValue }
}

/// Per-widget threshold alarm rule (Wave 2): turns card amber/red and can emit a 3D world beacon.
struct DashboardThresholdRule: Equatable, Codable {
    var comparator: ThresholdComparator
    var thresholdPercent: Double
    var severity: ThresholdSeverity
    var spawn3DBeacon: Bool = false
}

/// Recently inspected block remembered by `CustomDashboardStore` for 1-tap mix-and-match binding.
enum RecentBlockCategory: String, Codable {
    case fluid
    case item
    case power
    case machine

    var systemImage: String {
        switch self {
        case .fluid: return "drop.fill"
        case .item: return "shippingbox.fill"
        case .power: return "bolt.fill"
        case .machine: return "gearshape.fill"
        }
    }
}

struct RecentBlockEntry: Identifiable, Equatable, Codable {
    var id: String { "\(x),\(y),\(z)" }
    let x: Int
    let y: Int
    let z: Int
    var name: String
    var category: RecentBlockCategory
    var drawerSlotNames: [String] = []
    var dim: Int32? = nil
}

/// Data binding for a single widget — allows mixing single blocks, multi-block aggregates ("Total System Power"),
/// multi-stage production chains, embedded WAILA snapshots, and global telemetry inside ONE Custom GUI.
enum DashboardDataSource: Equatable, Codable {
    case systemMetric(SystemMetricKind)
    case worldBlock(x: Int, y: Int, z: Int, blockName: String, field: BlockFieldExtractor, dim: Int32? = nil)
    case multiBlockAggregate(blocks: [BoundBlockRef], field: BlockFieldExtractor, op: AggregateOp)
    case productionChain(stages: [ChainStageBinding])
    case wailaSnapshot(x: Int, y: Int, z: Int, blockName: String, dim: Int32? = nil)
    case staticText(String)

    // MARK: - SE-0295 Backward-Compatible Codable (preserves `_0` unlabeled keys & optional `dim`)

    private enum CodingKeys: String, CodingKey {
        case systemMetric
        case worldBlock
        case multiBlockAggregate
        case productionChain
        case wailaSnapshot
        case staticText
    }

    private enum UnlabeledKeys: String, CodingKey {
        case _0
    }

    private enum WorldBlockKeys: String, CodingKey {
        case x, y, z, blockName, field, dim
    }

    private enum MultiBlockAggregateKeys: String, CodingKey {
        case blocks, field, op
    }

    private enum ProductionChainKeys: String, CodingKey {
        case stages
    }

    private enum WailaSnapshotKeys: String, CodingKey {
        case x, y, z, blockName, dim
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let key = container.allKeys.first, container.allKeys.count == 1 else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected exactly one DashboardDataSource case key"
                )
            )
        }
        switch key {
        case .systemMetric:
            let nested = try container.nestedContainer(keyedBy: UnlabeledKeys.self, forKey: .systemMetric)
            self = .systemMetric(try nested.decode(SystemMetricKind.self, forKey: ._0))
        case .worldBlock:
            let nested = try container.nestedContainer(keyedBy: WorldBlockKeys.self, forKey: .worldBlock)
            self = .worldBlock(
                x: try nested.decode(Int.self, forKey: .x),
                y: try nested.decode(Int.self, forKey: .y),
                z: try nested.decode(Int.self, forKey: .z),
                blockName: try nested.decode(String.self, forKey: .blockName),
                field: try nested.decode(BlockFieldExtractor.self, forKey: .field),
                dim: try nested.decodeIfPresent(Int32.self, forKey: .dim)
            )
        case .multiBlockAggregate:
            let nested = try container.nestedContainer(keyedBy: MultiBlockAggregateKeys.self, forKey: .multiBlockAggregate)
            self = .multiBlockAggregate(
                blocks: try nested.decode([BoundBlockRef].self, forKey: .blocks),
                field: try nested.decode(BlockFieldExtractor.self, forKey: .field),
                op: try nested.decode(AggregateOp.self, forKey: .op)
            )
        case .productionChain:
            let nested = try container.nestedContainer(keyedBy: ProductionChainKeys.self, forKey: .productionChain)
            self = .productionChain(stages: try nested.decode([ChainStageBinding].self, forKey: .stages))
        case .wailaSnapshot:
            let nested = try container.nestedContainer(keyedBy: WailaSnapshotKeys.self, forKey: .wailaSnapshot)
            self = .wailaSnapshot(
                x: try nested.decode(Int.self, forKey: .x),
                y: try nested.decode(Int.self, forKey: .y),
                z: try nested.decode(Int.self, forKey: .z),
                blockName: try nested.decode(String.self, forKey: .blockName),
                dim: try nested.decodeIfPresent(Int32.self, forKey: .dim)
            )
        case .staticText:
            let nested = try container.nestedContainer(keyedBy: UnlabeledKeys.self, forKey: .staticText)
            self = .staticText(try nested.decode(String.self, forKey: ._0))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .systemMetric(let metric):
            var nested = container.nestedContainer(keyedBy: UnlabeledKeys.self, forKey: .systemMetric)
            try nested.encode(metric, forKey: ._0)
        case .worldBlock(let x, let y, let z, let blockName, let field, let dim):
            var nested = container.nestedContainer(keyedBy: WorldBlockKeys.self, forKey: .worldBlock)
            try nested.encode(x, forKey: .x)
            try nested.encode(y, forKey: .y)
            try nested.encode(z, forKey: .z)
            try nested.encode(blockName, forKey: .blockName)
            try nested.encode(field, forKey: .field)
            try nested.encodeIfPresent(dim, forKey: .dim)
        case .multiBlockAggregate(let blocks, let field, let op):
            var nested = container.nestedContainer(keyedBy: MultiBlockAggregateKeys.self, forKey: .multiBlockAggregate)
            try nested.encode(blocks, forKey: .blocks)
            try nested.encode(field, forKey: .field)
            try nested.encode(op, forKey: .op)
        case .productionChain(let stages):
            var nested = container.nestedContainer(keyedBy: ProductionChainKeys.self, forKey: .productionChain)
            try nested.encode(stages, forKey: .stages)
        case .wailaSnapshot(let x, let y, let z, let blockName, let dim):
            var nested = container.nestedContainer(keyedBy: WailaSnapshotKeys.self, forKey: .wailaSnapshot)
            try nested.encode(x, forKey: .x)
            try nested.encode(y, forKey: .y)
            try nested.encode(z, forKey: .z)
            try nested.encode(blockName, forKey: .blockName)
            try nested.encodeIfPresent(dim, forKey: .dim)
        case .staticText(let text):
            var nested = container.nestedContainer(keyedBy: UnlabeledKeys.self, forKey: .staticText)
            try nested.encode(text, forKey: ._0)
        }
    }

    var summaryLabel: String {
        switch self {
        case .systemMetric(let metric):
            return metric.displayName
        case .worldBlock(let x, let y, let z, let blockName, let field, _):
            return "\(blockName) (\(x), \(y), \(z)) · \(field.displayName)"
        case .multiBlockAggregate(let blocks, let field, let op):
            return "\(op.displayName) of \(blocks.count) block\(blocks.count == 1 ? "" : "s") · \(field.displayName)"
        case .productionChain(let stages):
            return stages.map(\.label).joined(separator: " → ")
        case .wailaSnapshot(let x, let y, let z, let blockName, _):
            return "WAILA PNG · \(blockName) (\(x), \(y), \(z))"
        case .staticText(let text):
            return text.isEmpty ? "Custom Label" : text
        }
    }

    var allBoundCoordsWithDim: [(x: Int, y: Int, z: Int, dim: Int32?)] {
        switch self {
        case .worldBlock(let x, let y, let z, _, _, let dim),
             .wailaSnapshot(let x, let y, let z, _, let dim):
            return [(x, y, z, dim)]
        case .multiBlockAggregate(let blocks, _, _):
            return blocks.map { ($0.x, $0.y, $0.z, $0.dim) }
        case .productionChain(let stages):
            return stages.flatMap { $0.blocks.map { ($0.x, $0.y, $0.z, $0.dim) } }
        default:
            return []
        }
    }

    var allBoundCoords: [(x: Int, y: Int, z: Int)] {
        allBoundCoordsWithDim.map { ($0.x, $0.y, $0.z) }
    }

    var boundBlockCoords: (x: Int, y: Int, z: Int)? {
        allBoundCoords.first
    }

    /// Only block sources whose extracted field produces a 0–100% fill/charge/progress ratio can evaluate threshold alarms.
    var supportsThresholdPercent: Bool {
        switch self {
        case .worldBlock(_, _, _, _, let field, _),
             .multiBlockAggregate(_, let field, _):
            return field.supportsThresholdPercent
        case .systemMetric, .productionChain, .wailaSnapshot, .staticText:
            return false
        }
    }

    /// Whether this source produces a runnable stored volume/amount for `.runway` widgets.
    var supportsRunway: Bool {
        switch self {
        case .worldBlock(_, _, _, _, let field, _):
            return field.supportsRunway
        case .multiBlockAggregate(let blocks, let field, _):
            return !blocks.isEmpty && field.supportsRunway
        case .systemMetric, .productionChain, .wailaSnapshot, .staticText:
            return false
        }
    }
}

/// A single customizable element inside a Custom Spatial Dashboard.
struct DashboardWidget: Identifiable, Equatable, Codable {
    let id: UUID
    var kind: DashboardWidgetKind
    var label: String
    var subtitle: String
    var accent: DashboardAccent
    /// `1` = half-width column card, `2` = full-width banner/graph/bar/chain.
    var colSpan: Int
    var source: DashboardDataSource
    /// Optional threshold alarm rule (`< 20%` → amber/red + optional 3D beacon).
    var threshold: DashboardThresholdRule? = nil

    init(
        id: UUID = UUID(),
        kind: DashboardWidgetKind,
        label: String,
        subtitle: String = "",
        accent: DashboardAccent = .cyan,
        colSpan: Int? = nil,
        source: DashboardDataSource,
        threshold: DashboardThresholdRule? = nil
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.subtitle = subtitle
        self.accent = accent
        self.colSpan = min(max(colSpan ?? kind.defaultColSpan, 1), 2)
        self.source = source
        self.threshold = threshold
    }
}

/// Wave 3 curated 1-tap GTNH Starter Dashboard Blueprints.
enum DashboardBlueprintKind: String, CaseIterable, Codable, Identifiable {
    case mainPowerGrid
    case ebfMultiblockWall
    case petrochemTankLine
    case ae2CropsEssentia

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mainPowerGrid: return "Main Power Grid"
        case .ebfMultiblockWall: return "EBF & Multiblock Wall"
        case .petrochemTankLine: return "Petrochem Tank Line"
        case .ae2CropsEssentia: return "AE2, CropsNH & Essentia"
        }
    }

    var subtitle: String {
        switch self {
        case .mainPowerGrid: return "LSC Reserve, Net EU/t Graph, Runway & TPS"
        case .ebfMultiblockWall: return "Recipe Progress, Alerts, MSPT & Pollution"
        case .petrochemTankLine: return "3-Stage Refinery Chain, Tank Fill & ETA"
        case .ae2CropsEssentia: return "AE2 Monitors, Crop Stats, Mana & Warded Jars"
        }
    }

    var icon: String {
        switch self {
        case .mainPowerGrid: return "bolt.batteryblock.fill"
        case .ebfMultiblockWall: return "flame.fill"
        case .petrochemTankLine: return "drop.triangle.fill"
        case .ae2CropsEssentia: return "sparkles"
        }
    }

    var accent: DashboardAccent {
        switch self {
        case .mainPowerGrid: return .cyan
        case .ebfMultiblockWall: return .amber
        case .petrochemTankLine: return .emerald
        case .ae2CropsEssentia: return .purple
        }
    }
}

/// A persisted user-authored Custom Spatial GUI (e.g., "Power Grid", "Petrochem Line", "EBF Array").
struct CustomDashboardSpec: Identifiable, Equatable, Codable {
    let id: String
    var title: String
    var icon: String
    var widgets: [DashboardWidget]

    /// All 4 Wave 3 1-Tap Starter Blueprints pre-populated with curated multi-widget layouts.
    static var starterBlueprints: [CustomDashboardSpec] {
        DashboardBlueprintKind.allCases.map { makeStarterBlueprint($0) }
    }

    static func mainPowerGridBlueprint(
        recentBlocks: [RecentBlockEntry] = [],
        defaultDim: Int32? = nil,
        id: String? = nil
    ) -> CustomDashboardSpec {
        makeStarterBlueprint(.mainPowerGrid, recentBlocks: recentBlocks, defaultDim: defaultDim, id: id)
    }

    static func ebfMultiblockWallBlueprint(
        recentBlocks: [RecentBlockEntry] = [],
        defaultDim: Int32? = nil,
        id: String? = nil
    ) -> CustomDashboardSpec {
        makeStarterBlueprint(.ebfMultiblockWall, recentBlocks: recentBlocks, defaultDim: defaultDim, id: id)
    }

    static func petrochemTankLineBlueprint(
        recentBlocks: [RecentBlockEntry] = [],
        defaultDim: Int32? = nil,
        id: String? = nil
    ) -> CustomDashboardSpec {
        makeStarterBlueprint(.petrochemTankLine, recentBlocks: recentBlocks, defaultDim: defaultDim, id: id)
    }

    static func ae2CropsEssentiaBlueprint(
        recentBlocks: [RecentBlockEntry] = [],
        defaultDim: Int32? = nil,
        id: String? = nil
    ) -> CustomDashboardSpec {
        makeStarterBlueprint(.ae2CropsEssentia, recentBlocks: recentBlocks, defaultDim: defaultDim, id: id)
    }

    /// Builds a Wave 3 Starter Blueprint, automatically binding matching blocks from `recentBlocks` when available
    /// and leaving unbound aggregates cleanly empty (zero bogus `(0,0,0)` polls) ready for 1-tap GUI Maker binding.
    static func makeStarterBlueprint(
        _ kind: DashboardBlueprintKind,
        recentBlocks: [RecentBlockEntry] = [],
        defaultDim: Int32? = nil,
        id: String? = nil
    ) -> CustomDashboardSpec {
        func refs(for category: RecentBlockCategory, limit: Int = 4) -> [BoundBlockRef] {
            recentBlocks
                .filter { $0.category == category }
                .prefix(limit)
                .map { BoundBlockRef(x: $0.x, y: $0.y, z: $0.z, blockName: $0.name, slot: nil, dim: $0.dim ?? defaultDim) }
        }

        let resolvedId = id ?? "blueprint-\(kind.rawValue)-\(UUID().uuidString.prefix(6))"

        switch kind {
        case .mainPowerGrid:
            let powerRefs = refs(for: .power)
            return CustomDashboardSpec(
                id: resolvedId,
                title: kind.title,
                icon: kind.icon,
                widgets: [
                    DashboardWidget(
                        kind: .sectionLabel,
                        label: "MAIN EU POWER GRID",
                        accent: .cyan,
                        colSpan: 2,
                        source: .staticText("Bind LSC, Battery Buffers & Generators from Recent Inspected Blocks")
                    ),
                    DashboardWidget(
                        kind: .progressBar,
                        label: "EU Storage Reserve",
                        subtitle: "Combined LSC / Battery Charge",
                        accent: .cyan,
                        colSpan: 2,
                        source: .multiBlockAggregate(blocks: powerRefs, field: .energyCharge, op: .sum),
                        threshold: DashboardThresholdRule(comparator: .below, thresholdPercent: 20.0, severity: .critical, spawn3DBeacon: true)
                    ),
                    DashboardWidget(
                        kind: .graph,
                        label: "Live Net EU/t Flow",
                        subtitle: "60s Power Trend",
                        accent: .emerald,
                        colSpan: 2,
                        source: .multiBlockAggregate(blocks: powerRefs, field: .energyRate, op: .sum)
                    ),
                    DashboardWidget(
                        kind: .runway,
                        label: "Grid Charge ETA",
                        subtitle: "Drain / Fill Runway",
                        accent: .cyan,
                        colSpan: 1,
                        source: .multiBlockAggregate(blocks: powerRefs, field: .energyCharge, op: .sum)
                    ),
                    DashboardWidget(
                        kind: .statusBadge,
                        label: "GT Grid Alerts",
                        subtitle: "Powerfail & Maint",
                        accent: .amber,
                        colSpan: 1,
                        source: .systemMetric(.alertCount)
                    ),
                    DashboardWidget(
                        kind: .metricText,
                        label: "Server TPS",
                        subtitle: "Tick Health",
                        accent: .blue,
                        colSpan: 1,
                        source: .systemMetric(.serverTps)
                    ),
                    DashboardWidget(
                        kind: .metricText,
                        label: "Tick MSPT",
                        subtitle: "50 ms Budget",
                        accent: .purple,
                        colSpan: 1,
                        source: .systemMetric(.serverMspt)
                    )
                ]
            )

        case .ebfMultiblockWall:
            let machineRefs = refs(for: .machine)
            return CustomDashboardSpec(
                id: resolvedId,
                title: kind.title,
                icon: kind.icon,
                widgets: [
                    DashboardWidget(
                        kind: .sectionLabel,
                        label: "EBF & MULTIBLOCK WALL",
                        accent: .amber,
                        colSpan: 2,
                        source: .staticText("Bind EBFs, Vacuum Freezers, AssLines & Mega Multiblocks from Recent Blocks")
                    ),
                    DashboardWidget(
                        kind: .progressBar,
                        label: "Active Recipe Progress",
                        subtitle: "Average Multiblock Cycle",
                        accent: .amber,
                        colSpan: 2,
                        source: .multiBlockAggregate(blocks: machineRefs, field: .machineProgress, op: .average)
                    ),
                    DashboardWidget(
                        kind: .statusBadge,
                        label: "Wall Run Status",
                        subtitle: "Active / Standby",
                        accent: .emerald,
                        colSpan: 1,
                        source: .multiBlockAggregate(blocks: machineRefs, field: .machineStatus, op: .sum)
                    ),
                    DashboardWidget(
                        kind: .statusBadge,
                        label: "GT Faults & Maint",
                        subtitle: "Structure & Mufflers",
                        accent: .red,
                        colSpan: 1,
                        source: .systemMetric(.alertCount)
                    ),
                    DashboardWidget(
                        kind: .graph,
                        label: "Server MSPT Trend",
                        subtitle: "60s Tick Load",
                        accent: .blue,
                        colSpan: 2,
                        source: .systemMetric(.serverMspt)
                    ),
                    DashboardWidget(
                        kind: .progressBar,
                        label: "Chunk Pollution",
                        subtitle: "GTNH Smog / Acid Rain Guard",
                        accent: .purple,
                        colSpan: 2,
                        source: .systemMetric(.chunkPollution)
                    )
                ]
            )

        case .petrochemTankLine:
            let fluidRefs = refs(for: .fluid, limit: 3)
            let stage1Blocks = fluidRefs.count >= 1 ? [fluidRefs[0]] : []
            let stage2Blocks = fluidRefs.count >= 2 ? [fluidRefs[1]] : []
            let stage3Blocks = fluidRefs.count >= 3 ? [fluidRefs[2]] : []
            return CustomDashboardSpec(
                id: resolvedId,
                title: kind.title,
                icon: kind.icon,
                widgets: [
                    DashboardWidget(
                        kind: .sectionLabel,
                        label: "PETROCHEM & FLUID PIPELINE",
                        accent: .emerald,
                        colSpan: 2,
                        source: .staticText("Track Crude -> Cracked / Naphtha -> Cetane-Boosted Diesel stages & tank runway")
                    ),
                    DashboardWidget(
                        kind: .productionChain,
                        label: "Refinery Pipeline",
                        subtitle: "Bottleneck Detector",
                        accent: .emerald,
                        colSpan: 2,
                        source: .productionChain(stages: [
                            ChainStageBinding(label: stage1Blocks.first?.blockName ?? "Crude Feedstock", blocks: stage1Blocks, field: .fluidLevel, accent: .amber),
                            ChainStageBinding(label: stage2Blocks.first?.blockName ?? "Distilled / Cracked", blocks: stage2Blocks, field: .fluidLevel, accent: .cyan),
                            ChainStageBinding(label: stage3Blocks.first?.blockName ?? "CBD / Fuel Buffer", blocks: stage3Blocks, field: .fluidLevel, accent: .emerald)
                        ])
                    ),
                    DashboardWidget(
                        kind: .progressBar,
                        label: "Total Tank Buffer Fill",
                        subtitle: "Combined Liters",
                        accent: .cyan,
                        colSpan: 2,
                        source: .multiBlockAggregate(blocks: fluidRefs, field: .fluidLevel, op: .sum),
                        threshold: DashboardThresholdRule(comparator: .below, thresholdPercent: 15.0, severity: .warn, spawn3DBeacon: true)
                    ),
                    DashboardWidget(
                        kind: .runway,
                        label: "Fuel Tank Runway",
                        subtitle: "Drain / Fill ETA",
                        accent: .amber,
                        colSpan: 1,
                        source: .multiBlockAggregate(blocks: fluidRefs, field: .fluidLevel, op: .sum)
                    ),
                    DashboardWidget(
                        kind: .metricText,
                        label: "Server TPS",
                        subtitle: "Live Tick Rate",
                        accent: .blue,
                        colSpan: 1,
                        source: .systemMetric(.serverTps)
                    ),
                    DashboardWidget(
                        kind: .graph,
                        label: "Fluid Buffer Trend (%)",
                        subtitle: "60s Fill Curve",
                        accent: .emerald,
                        colSpan: 2,
                        source: .multiBlockAggregate(blocks: fluidRefs, field: .fluidLevel, op: .sum)
                    )
                ]
            )

        case .ae2CropsEssentia:
            let itemRefs = refs(for: .item)
            let cropRefs = refs(for: .machine)
            let arcaneRefs = refs(for: .fluid) + refs(for: .power)
            return CustomDashboardSpec(
                id: resolvedId,
                title: kind.title,
                icon: kind.icon,
                widgets: [
                    DashboardWidget(
                        kind: .sectionLabel,
                        label: "AE2, CROPSNH & ARCANE RESERVES",
                        accent: .purple,
                        colSpan: 2,
                        source: .staticText("Wave 3 adapters: AE2 Monitors/Emitters, CropsNH stats, Warded Jars, Mana Pools & Info Panels")
                    ),
                    DashboardWidget(
                        kind: .graph,
                        label: "AE2 / Storage Count Trend",
                        subtitle: "60s Item & Emitter Stock",
                        accent: .cyan,
                        colSpan: 2,
                        source: .multiBlockAggregate(blocks: itemRefs, field: .storageCount, op: .sum)
                    ),
                    DashboardWidget(
                        kind: .progressBar,
                        label: "CropsNH Growth & Stats",
                        subtitle: "Maturity & G/Ga/Re",
                        accent: .emerald,
                        colSpan: 2,
                        source: .multiBlockAggregate(blocks: cropRefs, field: .machineProgress, op: .average)
                    ),
                    DashboardWidget(
                        kind: .progressBar,
                        label: "Essentia & Mana Reserves",
                        subtitle: "Warded Jars & Mana Pools",
                        accent: .purple,
                        colSpan: 2,
                        source: .multiBlockAggregate(blocks: Array(arcaneRefs.prefix(4)), field: .fluidLevel, op: .sum),
                        threshold: DashboardThresholdRule(comparator: .below, thresholdPercent: 20.0, severity: .warn, spawn3DBeacon: false)
                    ),
                    DashboardWidget(
                        kind: .runway,
                        label: "Stock Runway / ETA",
                        subtitle: "Net Flow Rate",
                        accent: .cyan,
                        colSpan: 1,
                        source: .multiBlockAggregate(blocks: itemRefs.isEmpty ? Array(arcaneRefs.prefix(2)) : itemRefs, field: .storageCount, op: .sum)
                    ),
                    DashboardWidget(
                        kind: .statusBadge,
                        label: "Solar & Day Cycle",
                        subtitle: "World Clock",
                        accent: .amber,
                        colSpan: 1,
                        source: .systemMetric(.worldTime)
                    )
                ]
            )
        }
    }

    /// Starter Power GUI skeleton: zero auto-scanned blocks — every tank, LSC, battery buffer,
    /// or generator is manually assigned by tapping a block in your base and choosing Assign!
    static func powerGridTemplate(id: String = "custom-power-\(UUID().uuidString.prefix(6))") -> CustomDashboardSpec {
        CustomDashboardSpec(
            id: id,
            title: "Power GUI",
            icon: "bolt.batteryblock.fill",
            widgets: [
                DashboardWidget(
                    kind: .sectionLabel,
                    label: "POWER & FUEL SYSTEMS",
                    accent: .cyan,
                    colSpan: 2,
                    source: .staticText("Tap Edit to assign your LSC, Battery Buffers, Fuel/Oil/Steam Tanks & Generators")
                ),
                DashboardWidget(
                    kind: .metricText,
                    label: "Server Tick",
                    subtitle: "Live TPS",
                    accent: .blue,
                    colSpan: 1,
                    source: .systemMetric(.serverTps)
                ),
                DashboardWidget(
                    kind: .statusBadge,
                    label: "GT Alerts",
                    subtitle: "Faults & Maint",
                    accent: .amber,
                    colSpan: 1,
                    source: .systemMetric(.alertCount)
                )
            ]
        )
    }

    static func blankTemplate(title: String = "Custom GUI") -> CustomDashboardSpec {
        CustomDashboardSpec(
            id: "custom-gui-\(UUID().uuidString.prefix(6))",
            title: title,
            icon: "rectangle.3.group.fill",
            widgets: [
                DashboardWidget(
                    kind: .sectionLabel,
                    label: "CUSTOM OVERVIEW",
                    accent: .cyan,
                    colSpan: 2,
                    source: .staticText("Tap Edit to add graphs, fill bars, text & bound blocks")
                )
            ]
        )
    }
}

struct ChainStageReading: Identifiable {
    let id: UUID
    let label: String
    let valueText: String
    let fillRatio: Double?
    let color: Color
    let primaryCoord: (x: Int, y: Int, z: Int)?
}

/// Live evaluated reading rendered by a `DashboardWidget` card at 1–4 Hz.
struct DashboardWidgetReading {
    let primaryText: String
    let secondaryText: String
    let progressRatio: Double?
    let accentColor: Color
    let history: [Double]
    let boundCoords: (x: Int, y: Int, z: Int)?
    var rateText: String? = nil
    var runwayText: String? = nil
    var alarmSeverity: ThresholdSeverity? = nil
    var chainStages: [ChainStageReading]? = nil
    var wailaImageBase64: String? = nil
}
