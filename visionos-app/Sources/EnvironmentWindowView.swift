import SwiftUI

/// Apple visionOS HIG Liquid Glass `Environment` Spatial GUI Window:
/// - Real-time Solar Arc Canvas + Minecraft Clock (`HH:MM`, `Day N`, Moon Phase)
/// - `Live Server Sync` toggle vs. smooth local `00:00 → 24:00` visual time scrubber
/// - Live Weather status + GTNH Uncovered-Machine Rain-Exposure warning + 90 fps `Weather FX` toggle
/// - 2×2 GTNH World & Biome Telemetry Grid (Biome Temp/Humidity for CropsNH/Forestry, Chunk Pollution gibbl, Altitude, Solar % & Light)
struct EnvironmentWindowView: View {
    @EnvironmentObject private var sceneManager: SceneManager

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                solarArcHeader
                Divider().overlay(Color.white.opacity(0.14))
                timeControlSection
                Divider().overlay(Color.white.opacity(0.14))
                weatherSection
                Divider().overlay(Color.white.opacity(0.14))
                gtnhTelemetryGrid
            }
            .padding(16)
        }
    }

    // MARK: - 1. Live Solar Arc & World Clock Header

    private var solarArcHeader: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { _ in
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(sceneManager.formattedWorldClock)
                                .font(.title.monospacedDigit().bold())
                                .foregroundStyle(Color.white)
                            Text(sceneManager.dayPhaseLabel)
                                .font(.caption.bold())
                                .foregroundStyle(Color.black)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.cyan, in: Capsule())
                        }
                        Text("Day \(sceneManager.dayCount) · \(sceneManager.dimensionName)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) {
                        HStack(spacing: 5) {
                            Image(systemName: sceneManager.moonSystemImage)
                                .font(.caption.bold())
                                .foregroundStyle(Color.indigo)
                            Text(sceneManager.moonPhaseName)
                                .font(.caption2.bold())
                                .foregroundStyle(Color.white.opacity(0.9))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.10), in: Capsule())

                        Text("Solar \(sceneManager.solarEfficiencyPercent)%")
                            .font(.caption2.monospacedDigit().bold())
                            .foregroundStyle(sceneManager.solarEfficiencyPercent > 50 ? Color.yellow : Color.secondary)
                    }
                }

                SolarArcCanvasView(
                    ticks: sceneManager.effectiveTimeTicks,
                    weather: sceneManager.effectiveWeather,
                    dimension: sceneManager.currentDimension
                )
                .frame(height: 68)
            }
        }
    }

    // MARK: - 2. Live Server Sync vs. Local Visual Time Scrubber

    private var timeControlSection: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { _ in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Day / Night Cycle")
                        .font(.caption.bold())
                        .foregroundStyle(Color.secondary)
                    Spacer()
                    Button {
                        if sceneManager.liveEnvSync {
                            // Seed manualTimeTicks from live clock BEFORE turning off Live Sync so clock never jumps to stale Noon!
                            sceneManager.manualTimeTicks = sceneManager.effectiveTimeTicks
                            sceneManager.liveEnvSync = false
                        } else {
                            sceneManager.liveEnvSync = true
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: sceneManager.liveEnvSync ? "antenna.radiowaves.left.and.right" : "hand.raised.fill")
                            Text(sceneManager.liveEnvSync ? "Live Sync: On" : "Manual Preview")
                                .font(.caption.bold())
                        }
                        .foregroundStyle(sceneManager.liveEnvSync ? Color.black : Color.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(sceneManager.liveEnvSync ? Color.green : Color.orange)
                    .contentShape(.hoverEffect, Capsule())
                    .hoverEffect(.highlight)
                }

                Slider(
                    value: Binding(
                        get: { Double(sceneManager.effectiveTimeTicks) },
                        set: { newVal in
                            sceneManager.manualTimeTicks = Float(newVal)
                            if sceneManager.liveEnvSync {
                                sceneManager.liveEnvSync = false
                            }
                        }
                    ),
                    in: 0...23999,
                    step: 100
                )
                .tint(Color.cyan)

                HStack(spacing: 8) {
                    timePresetBtn("Dawn", ticks: 0)
                    timePresetBtn("Noon", ticks: 6000)
                    timePresetBtn("Sunset", ticks: 12600)
                    timePresetBtn("Night", ticks: 18000)
                }
            }
        }
    }

    private func timePresetBtn(_ label: String, ticks: Float) -> some View {
        let diff = abs(sceneManager.manualTimeTicks - ticks)
        let wrapDist = min(diff, 24000.0 - diff)
        let isNear = !sceneManager.liveEnvSync && wrapDist < 900
        return Button {
            sceneManager.manualTimeTicks = ticks
            if sceneManager.liveEnvSync { sceneManager.liveEnvSync = false }
        } label: {
            Text(label)
                .font(.caption.bold())
                .foregroundStyle(Color.white)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .tint(isNear ? Color.orange : Color.white.opacity(0.14))
        .contentShape(.hoverEffect, Capsule())
        .hoverEffect(.highlight)
    }

    // MARK: - 3. Live Weather, GTNH Rain-Exposure Alert & 90 fps Weather FX

    private var weatherSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: sceneManager.effectiveWeather.systemImage)
                        .foregroundStyle(sceneManager.effectiveWeather == .clear ? Color.yellow : Color.cyan)
                    Text("Weather: \(sceneManager.effectiveWeather.rawValue)")
                        .font(.caption.bold())
                        .foregroundStyle(Color.white)
                }
                Spacer()
                if sceneManager.currentDimension == 0 {
                    Button {
                        sceneManager.weatherFxEnabled.toggle()
                    } label: {
                        Text(sceneManager.weatherFxEnabled ? "3D FX: On" : "3D FX: Off")
                            .font(.caption.bold())
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 42)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(sceneManager.weatherFxEnabled ? Color.cyan.opacity(0.55) : Color.gray.opacity(0.35))
                    .hoverEffect(.highlight)
                }
            }

            if sceneManager.isRainHazardActive {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.orange)
                    Text("Rain active in Overworld — check uncovered GregTech machines!")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.55), lineWidth: 1.0)
                )
            }

            if sceneManager.currentDimension != 0 {
                Text("Weather overrides apply in Overworld only (\(sceneManager.dimensionName) has no precipitation).")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                    Button {
                        sceneManager.manualWeatherOverride = nil
                    } label: {
                        Text("Live")
                            .font(.caption.bold())
                            .foregroundStyle(sceneManager.manualWeatherOverride == nil ? Color.black : Color.white)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(sceneManager.manualWeatherOverride == nil ? Color.green : Color.white.opacity(0.14))
                    .contentShape(.hoverEffect, Capsule())
                    .hoverEffect(.highlight)

                    ForEach(WeatherKind.allCases) { wk in
                        let active = sceneManager.manualWeatherOverride == wk
                        Button {
                            sceneManager.manualWeatherOverride = wk
                        } label: {
                            Text(wk.rawValue)
                                .font(.caption.bold())
                                .foregroundStyle(Color.white)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .tint(active ? Color.blue : Color.white.opacity(0.14))
                        .contentShape(.hoverEffect, Capsule())
                        .hoverEffect(.highlight)
                    }
                }
            }
        }
    }

    // MARK: - 4. GTNH World & Biome Telemetry Grid (2x2 Liquid Glass Cards)

    private var gtnhTelemetryGrid: some View {
        let pol = sceneManager.pollutionDisplay
        let humPct = Int(round(min(max(sceneManager.biomeHumidity, 0), 1) * 100))
        let tempLabel: String = sceneManager.biomeTemp <= 0.15 ? "Cold" : (sceneManager.biomeTemp >= 1.0 ? "Hot" : "Temperate")

        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
            envMetricCard(
                icon: "leaf.fill",
                title: "BIOME",
                value: sceneManager.biomeName,
                detail: "\(tempLabel) · \(humPct)% Humid",
                accent: Color.green
            )
            envMetricCard(
                icon: "smoke.fill",
                title: "POLLUTION",
                value: pol.valueText,
                detail: pol.tierLabel,
                accent: pol.color
            )
            envMetricCard(
                icon: "globe.americas.fill",
                title: "ALTITUDE",
                value: "Y \(sceneManager.playerAltitudeY)",
                detail: sceneManager.dimensionName,
                accent: Color.cyan
            )
            envMetricCard(
                icon: "sun.min.fill",
                title: "LIGHT LEVEL",
                value: "Sky \(sceneManager.skyLight) · Blk \(sceneManager.blockLight)",
                detail: sceneManager.blockLight <= 7 ? "Mob-spawnable at night" : "Mob-safe lit",
                accent: Color.yellow
            )
        }
    }

    private func envMetricCard(icon: String, title: String, value: String, detail: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.caption2.bold())
                    .foregroundStyle(accent)
                Text(title)
                    .font(.caption2.bold())
                    .foregroundStyle(Color.secondary)
                    .tracking(0.6)
            }
            Text(value)
                .font(.subheadline.monospacedDigit().bold())
                .foregroundStyle(Color.white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(detail)
                .font(.caption2)
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
        )
    }
}

/// Smooth SwiftUI Canvas visualizing the continuous Minecraft solar/lunar arc across the horizon.
private struct SolarArcCanvasView: View {
    let ticks: Float
    let weather: WeatherKind
    let dimension: Int32

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let horizonY = h * 0.78

            // Horizon line
            var horizon = Path()
            horizon.move(to: CGPoint(x: 10, y: horizonY))
            horizon.addLine(to: CGPoint(x: w - 10, y: horizonY))
            ctx.stroke(horizon, with: .color(.white.opacity(0.22)), lineWidth: 1.2)

            // Dashed sky arc
            var arc = Path()
            let steps = 48
            for i in 0...steps {
                let t = CGFloat(i) / CGFloat(steps)
                let x = 16 + t * (w - 32)
                let y = horizonY - sin(t * .pi) * (h * 0.62)
                if i == 0 { arc.move(to: CGPoint(x: x, y: y)) }
                else { arc.addLine(to: CGPoint(x: x, y: y)) }
            }
            ctx.stroke(arc, with: .color(.cyan.opacity(0.32)), style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))

            guard dimension == 0 else { return }

            let norm = Double(ticks.truncatingRemainder(dividingBy: 24000)) / 24000.0
            let isDay = norm < 0.5
            let progress = isDay ? (norm * 2.0) : ((norm - 0.5) * 2.0)
            let orbX = 16 + CGFloat(progress) * (w - 32)
            let orbY = horizonY - CGFloat(sin(progress * .pi)) * (h * 0.62)

            let orbColor: Color = isDay
                ? (weather == .storm ? Color.gray : Color.yellow)
                : Color.indigo
            let glowRect = CGRect(x: orbX - 13, y: orbY - 13, width: 26, height: 26)
            ctx.fill(Path(ellipseIn: glowRect), with: .color(orbColor.opacity(0.28)))
            let coreRect = CGRect(x: orbX - 6.5, y: orbY - 6.5, width: 13, height: 13)
            ctx.fill(Path(ellipseIn: coreRect), with: .color(orbColor))
        }
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
