import Foundation
import SwiftUI

/// Owns all persisted Custom Spatial Dashboards + rolling 60-sample sparkline histories for bound metrics & blocks.
/// Decoupled from RealityKit 90 Hz loops so graph updates (1 Hz) never trigger 3D scene rebuilds.
@MainActor
final class CustomDashboardStore: ObservableObject {
    @Published var dashboards: [CustomDashboardSpec] = []
    @Published var activeDashboardId: String? = nil
    /// Rolling time-series history (up to 60 samples) keyed by widget UUID for sparkline graphs.
    @Published private(set) var histories: [UUID: [Double]] = [:]
    /// Latest live `InspectResult` cache keyed by `"x,y,z"` for manually-assigned block widgets.
    @Published private(set) var blockSnapshots: [String: InspectResult] = [:]
    /// Latest live 1 Hz polled metrics keyed by `"x,y,z"` ONLY for explicitly user-assigned blocks.
    @Published private(set) var polledBlockMetrics: [String: AssignedBlockMetric] = [:]

    private static let persistenceKey = "gtnhvision.customDashboards.v1"
    private let maxHistorySamples = 60
    private let maxBlockSnapshots = 64
    private let ephemeral: Bool
    private var lastObservedDimension: Int32? = nil

    init(ephemeral: Bool = false) {
        self.ephemeral = ephemeral
        if !ephemeral {
            load()
        }
        if dashboards.isEmpty {
            let starter = CustomDashboardSpec.powerGridTemplate(id: "custom-power-default")
            dashboards = [starter]
            activeDashboardId = starter.id
            save()
        } else {
            activeDashboardId = dashboards.first?.id
        }
    }

    func clearLiveCaches() {
        polledBlockMetrics.removeAll()
        blockSnapshots.removeAll()
    }

    var activeDashboard: CustomDashboardSpec? {
        if let id = activeDashboardId, let found = dashboards.first(where: { $0.id == id }) {
            return found
        }
        return dashboards.first
    }

    /// Returns all unique `(x, y, z)` coordinates explicitly assigned across all saved Custom GUIs.
    var allAssignedBlockCoords: [(x: Int, y: Int, z: Int)] {
        var seen = Set<String>()
        var out: [(x: Int, y: Int, z: Int)] = []
        for dash in dashboards {
            for widget in dash.widgets {
                if let c = widget.source.boundBlockCoords {
                    let k = "\(c.x),\(c.y),\(c.z)"
                    if seen.insert(k).inserted {
                        out.append(c)
                    }
                }
            }
        }
        return out
    }

    // MARK: - Live Telemetry & Explicit Assigned-Block Ingestion

    func recordTelemetry(_ tick: TelemetryTick, alertCount: Int) {
        if let dim = tick.dim {
            if let prev = lastObservedDimension, prev != dim {
                clearLiveCaches()
            }
            lastObservedDimension = dim
        }
        for dash in dashboards {
            for widget in dash.widgets where widget.kind == .graph {
                guard case .systemMetric(let metric) = widget.source else { continue }
                let sample: Double?
                switch metric {
                case .serverTps: sample = Double(tick.tps)
                case .serverMspt: sample = Double(tick.mspt)
                case .alertCount: sample = Double(alertCount)
                case .chunkPollution: sample = tick.pollution.flatMap { $0 >= 0 ? Double($0) : nil }
                case .worldTime:
                    if let wt = tick.worldTime {
                        let angle = (Double(((wt % 24000) + 24000) % 24000) / 24000.0) * Double.pi * 2.0
                        sample = max(0.0, sin(angle)) * 100.0
                    } else {
                        sample = nil
                    }
                case .weather: sample = Double(tick.rainStrength ?? 0.0) * 100.0
                case .biome: sample = Double(tick.biomeHumidity ?? 0.0) * 100.0
                }
                if let sample {
                    appendHistory(widgetId: widget.id, value: sample)
                }
            }
        }
    }

    func recordPolledBlockMetrics(_ metrics: [AssignedBlockMetric]) {
        for m in metrics {
            polledBlockMetrics[m.coordKey] = m
        }
        for dash in dashboards {
            for widget in dash.widgets where widget.kind == .graph {
                guard case .worldBlock(let bx, let by, let bz, _, let field) = widget.source,
                      let m = polledBlockMetrics["\(bx),\(by),\(bz)"] else { continue }
                let sample: Double?
                switch field {
                case .energyCharge: sample = m.euPercent
                case .energyRate: sample = m.euRateNum
                case .fluidLevel: sample = m.fluidPercent
                case .machineProgress: sample = m.progress.map { Double($0) * 100.0 }
                case .storageCount: sample = m.itemCount.map { Double($0) }
                case .machineStatus: sample = nil
                }
                if let sample {
                    appendHistory(widgetId: widget.id, value: sample)
                }
            }
        }
    }

    func recordBlockInspect(_ result: InspectResult) {
        let key = "\(result.x),\(result.y),\(result.z)"
        if blockSnapshots.count >= maxBlockSnapshots && blockSnapshots[key] == nil,
           let oldestKey = blockSnapshots.keys.first {
            blockSnapshots.removeValue(forKey: oldestKey)
        }
        blockSnapshots[key] = result.strippingWailaImage()
    }

    /// Evaluates live display values for a single widget from either global server metrics or its explicitly assigned block.
    func resolveReading(
        for widget: DashboardWidget,
        bridge: BridgeClient,
        sceneManager: SceneManager
    ) -> DashboardWidgetReading {
        let hist = histories[widget.id] ?? []

        switch widget.source {
        case .staticText(let text):
            return DashboardWidgetReading(
                primaryText: text.isEmpty ? widget.label : text,
                secondaryText: widget.subtitle,
                progressRatio: nil,
                accentColor: widget.accent.color,
                history: hist,
                boundCoords: nil
            )

        case .systemMetric(let metric):
            switch metric {
            case .serverTps:
                let tps = bridge.tpsDisplay
                let color: Color = tps < 15 ? Color.red : (tps < 18.5 ? Color.orange : Color.green)
                return DashboardWidgetReading(
                    primaryText: String(format: "%.1f TPS", tps),
                    secondaryText: String(format: "%.1f ms/tick", bridge.msptDisplay),
                    progressRatio: min(max(Double(tps) / 20.0, 0.0), 1.0),
                    accentColor: color,
                    history: hist,
                    boundCoords: nil
                )

            case .serverMspt:
                let mspt = bridge.msptDisplay
                let color: Color = mspt > 45 ? Color.red : (mspt > 32 ? Color.orange : widget.accent.color)
                return DashboardWidgetReading(
                    primaryText: String(format: "%.1f ms", mspt),
                    secondaryText: "50 ms tick budget",
                    progressRatio: min(max(Double(mspt) / 50.0, 0.0), 1.0),
                    accentColor: color,
                    history: hist,
                    boundCoords: nil
                )

            case .alertCount:
                let count = sceneManager.alertBeacons.count
                return DashboardWidgetReading(
                    primaryText: count == 0 ? "All Healthy" : "\(count) Active",
                    secondaryText: count == 0 ? "0 faults / maint" : (sceneManager.alertBeacons.first?.label ?? "Check alerts"),
                    progressRatio: nil,
                    accentColor: count == 0 ? Color.green : Color.orange,
                    history: hist,
                    boundCoords: sceneManager.alertBeacons.first.map { ($0.x, $0.y, $0.z) }
                )

            case .worldTime:
                return DashboardWidgetReading(
                    primaryText: "\(sceneManager.formattedWorldClock) · \(sceneManager.dayPhaseLabel)",
                    secondaryText: "Day \(sceneManager.dayCount) · Solar \(sceneManager.solarEfficiencyPercent)%",
                    progressRatio: Double(sceneManager.solarEfficiencyPercent) / 100.0,
                    accentColor: sceneManager.solarEfficiencyPercent > 40 ? Color.yellow : Color.indigo,
                    history: hist,
                    boundCoords: nil
                )

            case .weather:
                let hazard = sceneManager.isRainHazardActive
                return DashboardWidgetReading(
                    primaryText: sceneManager.effectiveWeather.rawValue,
                    secondaryText: hazard ? "Rain Hazard: Check GT Machines" : sceneManager.dimensionName,
                    progressRatio: Double(sceneManager.rainStrength),
                    accentColor: hazard ? Color.orange : Color.cyan,
                    history: hist,
                    boundCoords: nil
                )

            case .biome:
                let hum = Int(round(min(max(sceneManager.biomeHumidity, 0), 1) * 100))
                let temp = sceneManager.biomeTemp <= 0.15 ? "Cold" : (sceneManager.biomeTemp >= 1.0 ? "Hot" : "Temperate")
                return DashboardWidgetReading(
                    primaryText: sceneManager.biomeName,
                    secondaryText: "\(temp) · \(hum)% Humidity",
                    progressRatio: Double(min(max(sceneManager.biomeHumidity, 0), 1)),
                    accentColor: Color.green,
                    history: hist,
                    boundCoords: nil
                )

            case .chunkPollution:
                let pol = sceneManager.pollutionDisplay
                let ratio: Double? = sceneManager.chunkPollution >= 0
                    ? min(Double(sceneManager.chunkPollution) / 1_000_000.0, 1.0)
                    : nil
                return DashboardWidgetReading(
                    primaryText: pol.valueText,
                    secondaryText: pol.tierLabel,
                    progressRatio: ratio,
                    accentColor: pol.color,
                    history: hist,
                    boundCoords: nil
                )
            }

        case .worldBlock(let x, let y, let z, let blockName, let field):
            let key = "\(x),\(y),\(z)"
            let m = polledBlockMetrics[key]
            let snap = blockSnapshots[key]
            let displayName = (m?.name.isEmpty == false ? m!.name : nil) ?? snap?.name ?? blockName

            switch field {
            case .energyCharge:
                if let pct = m?.euPercent, let st = m?.euStored, let cap = m?.euCapacity {
                    let col: Color = pct < 15 ? Color.red : (pct < 40 ? Color.orange : widget.accent.color)
                    return DashboardWidgetReading(
                        primaryText: String(format: "%.1f%%", pct),
                        secondaryText: "\(st) / \(cap)",
                        progressRatio: min(max(pct / 100.0, 0.0), 1.0),
                        accentColor: col,
                        history: hist,
                        boundCoords: (x, y, z)
                    )
                }
                return DashboardWidgetReading(
                    primaryText: "—",
                    secondaryText: "\(displayName) (\(x), \(y), \(z))",
                    progressRatio: 0.0,
                    accentColor: Color.secondary,
                    history: hist,
                    boundCoords: (x, y, z)
                )

            case .energyRate:
                let rate = (m?.euRate?.isEmpty == false ? m!.euRate! : nil) ?? snap?.euText ?? "0 EU/t"
                let col: Color = rate.hasPrefix("-") ? Color.orange : widget.accent.color
                return DashboardWidgetReading(
                    primaryText: rate,
                    secondaryText: displayName,
                    progressRatio: nil,
                    accentColor: col,
                    history: hist,
                    boundCoords: (x, y, z)
                )

            case .fluidLevel:
                if let pct = m?.fluidPercent, let st = m?.fluidStored, let cap = m?.fluidCapacity, cap > 0 {
                    let fn = (m?.fluidName?.isEmpty == false) ? m!.fluidName! : "Empty"
                    let col: Color = pct < 12 ? Color.red : (pct < 35 ? Color.orange : widget.accent.color)
                    return DashboardWidgetReading(
                        primaryText: String(format: "%.1f%%", pct),
                        secondaryText: "\(Self.formatCompactLiters(st)) / \(Self.formatCompactLiters(cap)) \(fn)",
                        progressRatio: min(max(pct / 100.0, 0.0), 1.0),
                        accentColor: col,
                        history: hist,
                        boundCoords: (x, y, z)
                    )
                }
                return DashboardWidgetReading(
                    primaryText: "—",
                    secondaryText: "\(displayName) (\(x), \(y), \(z))",
                    progressRatio: 0.0,
                    accentColor: Color.secondary,
                    history: hist,
                    boundCoords: (x, y, z)
                )

            case .machineProgress:
                let prog = Double(m?.progress ?? snap?.progress ?? 0.0)
                let pText = (m?.progressText?.isEmpty == false ? m!.progressText! : nil)
                    ?? (snap?.progressText.isEmpty == false ? snap!.progressText : nil)
                    ?? String(format: "%.0f%%", prog * 100.0)
                return DashboardWidgetReading(
                    primaryText: pText,
                    secondaryText: displayName,
                    progressRatio: min(max(prog, 0.0), 1.0),
                    accentColor: widget.accent.color,
                    history: hist,
                    boundCoords: (x, y, z)
                )

            case .machineStatus:
                let st = (m?.status.isEmpty == false ? m!.status : nil) ?? snap?.status ?? "Standby"
                let low = st.lowercased()
                let col: Color = (low.contains("fail") || low.contains("error") || low.contains("incomplete") || low.contains("muffler"))
                    ? Color.red
                    : (low.contains("maint") ? Color.orange : (low.contains("run") ? Color.green : Color.secondary))
                return DashboardWidgetReading(
                    primaryText: st,
                    secondaryText: displayName,
                    progressRatio: nil,
                    accentColor: col,
                    history: hist,
                    boundCoords: (x, y, z)
                )

            case .storageCount:
                if let cnt = m?.itemCount {
                    let cap = m?.itemCapacity ?? 0
                    let ratio: Double? = cap > 0 ? min(max(Double(cnt) / Double(cap), 0.0), 1.0) : nil
                    let itemLbl = (m?.itemName?.isEmpty == false) ? m!.itemName! : displayName
                    return DashboardWidgetReading(
                        primaryText: "\(cnt)",
                        secondaryText: cap > 0 ? "\(itemLbl) (max \(cap))" : itemLbl,
                        progressRatio: ratio,
                        accentColor: widget.accent.color,
                        history: hist,
                        boundCoords: (x, y, z)
                    )
                }
                return DashboardWidgetReading(
                    primaryText: "—",
                    secondaryText: displayName,
                    progressRatio: nil,
                    accentColor: Color.secondary,
                    history: hist,
                    boundCoords: (x, y, z)
                )
            }
        }
    }

    private static func formatCompactLiters(_ liters: Int64) -> String {
        let d = Double(liters)
        if d >= 1_000_000_000 { return String(format: "%.2fB L", d / 1_000_000_000) }
        if d >= 1_000_000 { return String(format: "%.2fM L", d / 1_000_000) }
        if d >= 1_000 { return String(format: "%.1fk L", d / 1_000) }
        return "\(liters) L"
    }

    // MARK: - Dashboard & Widget Editing CRUD

    @discardableResult
    func createPowerTemplate() -> CustomDashboardSpec {
        let spec = CustomDashboardSpec.powerGridTemplate()
        dashboards.append(spec)
        activeDashboardId = spec.id
        save()
        return spec
    }

    @discardableResult
    func createBlankDashboard(title: String = "Custom GUI") -> CustomDashboardSpec {
        let spec = CustomDashboardSpec.blankTemplate(title: title)
        dashboards.append(spec)
        activeDashboardId = spec.id
        save()
        return spec
    }

    func renameDashboard(id: String, title: String) {
        guard let idx = dashboards.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            dashboards[idx].title = trimmed
            save()
        }
    }

    func deleteDashboard(id: String) {
        if let removed = dashboards.first(where: { $0.id == id }) {
            for w in removed.widgets {
                histories.removeValue(forKey: w.id)
            }
        }
        dashboards.removeAll { $0.id == id }
        if activeDashboardId == id {
            activeDashboardId = dashboards.first?.id
        }
        save()
    }

    func addWidget(to dashboardId: String, widget: DashboardWidget) {
        guard let idx = dashboards.firstIndex(where: { $0.id == dashboardId }) else { return }
        dashboards[idx].widgets.append(widget)
        save()
    }

    func updateWidget(in dashboardId: String, widget: DashboardWidget) {
        guard let dIdx = dashboards.firstIndex(where: { $0.id == dashboardId }),
              let wIdx = dashboards[dIdx].widgets.firstIndex(where: { $0.id == widget.id }) else { return }
        let old = dashboards[dIdx].widgets[wIdx]
        if old.source != widget.source || old.kind != widget.kind {
            histories.removeValue(forKey: widget.id)
        }
        dashboards[dIdx].widgets[wIdx] = widget
        save()
    }

    func removeWidget(from dashboardId: String, widgetId: UUID) {
        guard let dIdx = dashboards.firstIndex(where: { $0.id == dashboardId }) else { return }
        dashboards[dIdx].widgets.removeAll { $0.id == widgetId }
        histories.removeValue(forKey: widgetId)
        save()
    }

    func moveWidget(in dashboardId: String, widgetId: UUID, delta: Int) {
        guard let dIdx = dashboards.firstIndex(where: { $0.id == dashboardId }),
              let wIdx = dashboards[dIdx].widgets.firstIndex(where: { $0.id == widgetId }) else { return }
        let target = wIdx + delta
        guard target >= 0 && target < dashboards[dIdx].widgets.count else { return }
        dashboards[dIdx].widgets.swapAt(wIdx, target)
        save()
    }

    func toggleWidgetColSpan(in dashboardId: String, widgetId: UUID) {
        guard let dIdx = dashboards.firstIndex(where: { $0.id == dashboardId }),
              let wIdx = dashboards[dIdx].widgets.firstIndex(where: { $0.id == widgetId }) else { return }
        dashboards[dIdx].widgets[wIdx].colSpan = (dashboards[dIdx].widgets[wIdx].colSpan == 2) ? 1 : 2
        save()
    }

    // MARK: - Helpers & Persistence

    private func appendHistory(widgetId: UUID, value: Double) {
        guard value.isFinite else { return }
        var arr = histories[widgetId] ?? []
        arr.append(value)
        if arr.count > maxHistorySamples {
            arr.removeFirst(arr.count - maxHistorySamples)
        }
        histories[widgetId] = arr
    }

    private static func parseCompactRate(_ str: String?) -> Double? {
        guard let str else { return nil }
        let cleaned = str.replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "EU/t", with: "")
            .replacingOccurrences(of: "EU", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        var mul = 1.0
        var numStr = cleaned
        if numStr.hasSuffix("G") { mul = 1e9; numStr.removeLast() }
        else if numStr.hasSuffix("M") { mul = 1e6; numStr.removeLast() }
        else if numStr.hasSuffix("k") || numStr.hasSuffix("K") { mul = 1e3; numStr.removeLast() }
        else if numStr.hasSuffix("T") { mul = 1e12; numStr.removeLast() }
        if let v = Double(numStr.trimmingCharacters(in: .whitespaces)) {
            return v * mul
        }
        return nil
    }

    private func save() {
        guard !ephemeral else { return }
        if let data = try? JSONEncoder().encode(dashboards) {
            UserDefaults.standard.set(data, forKey: Self.persistenceKey)
        }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.persistenceKey),
              let decoded = try? JSONDecoder().decode([CustomDashboardSpec].self, from: data) else {
            return
        }
        dashboards = decoded
    }
}
