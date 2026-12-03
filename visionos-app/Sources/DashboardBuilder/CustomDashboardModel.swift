import Foundation
import SwiftUI

/// Visual widget types supported in the Apple visionOS HIG Custom Spatial GUI Builder.
enum DashboardWidgetKind: String, CaseIterable, Codable, Identifiable {
    case graph
    case progressBar
    case metricText
    case statusBadge
    case sectionLabel

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .graph: return "Live Graph"
        case .progressBar: return "Fill Bar"
        case .metricText: return "Metric Text"
        case .statusBadge: return "Status Pill"
        case .sectionLabel: return "Section Label"
        }
    }

    var systemImage: String {
        switch self {
        case .graph: return "chart.xyaxis.line"
        case .progressBar: return "gauge.with.dots.needle.67percent"
        case .metricText: return "textformat.123"
        case .statusBadge: return "checkmark.seal.fill"
        case .sectionLabel: return "text.alignleft"
        }
    }

    var defaultColSpan: Int {
        switch self {
        case .graph, .progressBar, .sectionLabel: return 2
        case .metricText, .statusBadge: return 1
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
}

/// Data binding for a single widget — allows combining widgets from multiple blocks AND system telemetry
/// inside one unified custom spatial dashboard.
enum DashboardDataSource: Equatable, Codable {
    case systemMetric(SystemMetricKind)
    case worldBlock(x: Int, y: Int, z: Int, blockName: String, field: BlockFieldExtractor)
    case staticText(String)

    var summaryLabel: String {
        switch self {
        case .systemMetric(let metric):
            return metric.displayName
        case .worldBlock(let x, let y, let z, let blockName, let field):
            return "\(blockName) (\(x), \(y), \(z)) · \(field.displayName)"
        case .staticText(let text):
            return text.isEmpty ? "Custom Label" : text
        }
    }

    var boundBlockCoords: (x: Int, y: Int, z: Int)? {
        if case .worldBlock(let x, let y, let z, _, _) = self {
            return (x, y, z)
        }
        return nil
    }
}

/// A single customizable element inside a Custom Spatial Dashboard.
struct DashboardWidget: Identifiable, Equatable, Codable {
    let id: UUID
    var kind: DashboardWidgetKind
    var label: String
    var subtitle: String
    var accent: DashboardAccent
    /// `1` = half-width column card, `2` = full-width banner/graph/bar.
    var colSpan: Int
    var source: DashboardDataSource

    init(
        id: UUID = UUID(),
        kind: DashboardWidgetKind,
        label: String,
        subtitle: String = "",
        accent: DashboardAccent = .cyan,
        colSpan: Int? = nil,
        source: DashboardDataSource
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.subtitle = subtitle
        self.accent = accent
        self.colSpan = min(max(colSpan ?? kind.defaultColSpan, 1), 2)
        self.source = source
    }
}

/// A persisted user-authored Custom Spatial GUI (e.g., "Power Grid", "Petrochem Line", "EBF Array").
struct CustomDashboardSpec: Identifiable, Equatable, Codable {
    let id: String
    var title: String
    var icon: String
    var widgets: [DashboardWidget]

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

/// Live evaluated reading rendered by a `DashboardWidget` card at 1–4 Hz.
struct DashboardWidgetReading {
    let primaryText: String
    let secondaryText: String
    let progressRatio: Double?
    let accentColor: Color
    let history: [Double]
    let boundCoords: (x: Int, y: Int, z: Int)?
}
