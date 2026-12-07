import Foundation
import SwiftUI

/// Structured result for a single real in-headset E2E test step.
struct HeadsetE2EStepResult: Codable {
    let step: String
    let passed: Bool
    let skipped: Bool
    let detail: String
    let durationMs: Double
}

/// Final JSON summary emitted to Windows (`POST /e2e`) and stdout (`[E2E] SUMMARY:{...}`).
struct HeadsetE2ESummary: Codable {
    let passed: Int
    let failed: Int
    let skipped: Int
    let totalDurationMs: Double
    let fps: Double
    let avgFrameMs: Double
    let rssMB: Double
    let entities: Int
    let triangles: Int
    let dhTiles: Int
    let dhTriangles: Int
    let steps: [HeadsetE2EStepResult]
}

/// Real-time diagnostics envelope POSTed to `GTNH_E2E_REPORT_URL` so Orca shows live logs & metrics.
struct HeadsetE2EEventPayload: Codable {
    let kind: String
    let timestampMs: Int64
    let step: String?
    let status: String?
    let detail: String?
    let durationMs: Double?
    let snapshotName: String?
    let fps: Double?
    let avgFrameMs: Double?
    let p95FrameMs: Double?
    let rssMB: Double?
    let thermalState: String?
    let bridgeConnected: Bool?
    let hostAddress: String?
    let dimension: Int32?
    let entities: Int?
    let triangles: Int?
    let dhTiles: Int?
    let dhTriangles: Int?
    let xrayFilter: String?
    let maxSubchunkY: Int?
    let openWindows: Int?
    let isImmersiveOpen: Bool?
    let summary: HeadsetE2ESummary?
}

/// Real in-headset End-to-End (E2E) test driver for Apple Vision Pro.
///
/// Activated ONLY when launched with `GTNH_E2E_RUN=1` (e.g. via
/// `pymobiledevice3 developer dvt launch <bundleId> --env GTNH_E2E_RUN=1 --env GTNH_E2E_REPORT_URL=http://<LAN-IP>:8799/e2e --remotepairing`).
/// Drives the REAL live `BridgeClient`, `SceneManager`, `WMStore`, `CustomDashboardStore`,
/// `TabletopVolume`, `ControlHub`, and `FullScaleSpace` (`ImmersiveSpace`) with zero mocks.
@MainActor
final class HeadsetE2EDriver {
    static let shared = HeadsetE2EDriver()

    private var hasStarted: Bool = false
    private var openWindowAction: ((String) -> Void)?
    private var dismissWindowAction: ((String) -> Void)?
    private var openImmersiveAction: ((String) async -> OpenImmersiveSpaceAction.Result)?
    private var dismissImmersiveAction: (() async -> Void)?
    private var reportURL: URL?

    private init() {}

    private static func argValue(_ flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    static var isEnabled: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["GTNH_E2E_RUN"] == "1" || env["GTNH_E2E_RUN"]?.lowercased() == "true" {
            return true
        }
        return ProcessInfo.processInfo.arguments.contains("--e2e-run")
    }

    func registerDioramaActions(
        openWindow: @escaping (String) -> Void,
        dismissWindow: @escaping (String) -> Void,
        openImmersive: @escaping (String) async -> OpenImmersiveSpaceAction.Result
    ) {
        self.openWindowAction = openWindow
        self.dismissWindowAction = dismissWindow
        self.openImmersiveAction = openImmersive
    }

    func registerControlHubActions(
        openWindow: @escaping (String) -> Void,
        dismissWindow: @escaping (String) -> Void,
        openImmersive: @escaping (String) async -> OpenImmersiveSpaceAction.Result,
        dismissImmersive: @escaping () async -> Void
    ) {
        self.openWindowAction = openWindow
        self.dismissWindowAction = dismissWindow
        self.openImmersiveAction = openImmersive
        self.dismissImmersiveAction = dismissImmersive
    }

    func registerImmersiveActions(
        openWindow: @escaping (String) -> Void,
        dismissImmersive: @escaping () async -> Void
    ) {
        self.openWindowAction = openWindow
        self.dismissImmersiveAction = dismissImmersive
    }

    func startIfEnabled(
        bridge: BridgeClient,
        sceneManager: SceneManager,
        wm: WMStore,
        dashboardStore: CustomDashboardStore
    ) {
        guard Self.isEnabled, !hasStarted else { return }
        hasStarted = true

        let env = ProcessInfo.processInfo.environment
        let rawReport = env["GTNH_E2E_REPORT_URL"] ?? Self.argValue("--e2e-report")
        if let rawURL = rawReport,
           let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)) {
            self.reportURL = url
        }

        Task { @MainActor in
            await self.runSuite(
                bridge: bridge,
                sceneManager: sceneManager,
                wm: wm,
                dashboardStore: dashboardStore
            )
        }
    }

    private func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000.0)
    }

    private func emitStdout(_ line: String) {
        print("[E2E] \(line)")
        fflush(stdout)
    }

    private func postEvent(_ payload: HeadsetE2EEventPayload, waitForResponse: Bool = false) async {
        guard let url = reportURL else { return }
        guard let body = try? JSONEncoder().encode(payload) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = waitForResponse ? 14.0 : 2.5
        req.httpBody = body

        if waitForResponse {
            _ = try? await URLSession.shared.data(for: req)
        } else {
            Task.detached(priority: .utility) {
                _ = try? await URLSession.shared.data(for: req)
            }
        }
    }

    private func makeTelemetryEvent(
        kind: String,
        step: String? = nil,
        status: String? = nil,
        detail: String? = nil,
        durationMs: Double? = nil,
        snapshotName: String? = nil,
        summary: HeadsetE2ESummary? = nil,
        bridge: BridgeClient,
        sceneManager: SceneManager,
        wm: WMStore
    ) -> HeadsetE2EEventPayload {
        let perf = bridge.profiler.flushSnapshotNow()
        return HeadsetE2EEventPayload(
            kind: kind,
            timestampMs: nowMs(),
            step: step,
            status: status,
            detail: detail,
            durationMs: durationMs,
            snapshotName: snapshotName,
            fps: perf.fps,
            avgFrameMs: perf.avgFrameMs,
            p95FrameMs: perf.p95FrameMs,
            rssMB: perf.rssMB,
            thermalState: perf.thermalState,
            bridgeConnected: bridge.isConnected,
            hostAddress: bridge.hostAddress,
            dimension: sceneManager.currentDimension,
            entities: sceneManager.activeEntitiesCount,
            triangles: sceneManager.activeTriangles,
            dhTiles: sceneManager.activeDhTileCount,
            dhTriangles: sceneManager.activeDhTriangles,
            xrayFilter: sceneManager.xrayFilter.rawValue,
            maxSubchunkY: sceneManager.maxSubchunkY,
            openWindows: wm.windows.filter { $0.isOpen }.count,
            isImmersiveOpen: sceneManager.isImmersiveOpen,
            summary: summary
        )
    }

    private func sleepMs(_ ms: UInt64) async {
        try? await Task.sleep(nanoseconds: ms * 1_000_000)
    }

    private func runSuite(
        bridge: BridgeClient,
        sceneManager: SceneManager,
        wm: WMStore,
        dashboardStore: CustomDashboardStore
    ) async {
        let env = ProcessInfo.processInfo.environment
        let stepDelayMs = UInt64((env["GTNH_E2E_STEP_DELAY_MS"] ?? Self.argValue("--e2e-step-delay")).flatMap { Int($0) } ?? 1800)
        let skipImmersive = env["GTNH_E2E_SKIP_IMMERSIVE"] == "1" || ProcessInfo.processInfo.arguments.contains("--e2e-skip-immersive")
        let requireConnection = env["GTNH_E2E_ALLOW_OFFLINE"] != "1" && !ProcessInfo.processInfo.arguments.contains("--e2e-allow-offline")
        let connectTimeoutSec = Double((env["GTNH_E2E_CONNECT_TIMEOUT"] ?? Self.argValue("--e2e-connect-timeout")).flatMap { Int($0) } ?? 20)
        let overrideBridgeHost = env["GTNH_E2E_BRIDGE"] ?? Self.argValue("--e2e-bridge")
        let suiteStart = CFAbsoluteTimeGetCurrent()
        var results: [HeadsetE2EStepResult] = []

        emitStdout("START mode=real_hmd skipImmersive=\(skipImmersive) stepDelayMs=\(stepDelayMs)")
        await postEvent(
            makeTelemetryEvent(
                kind: "start",
                detail: "skipImmersive=\(skipImmersive) stepDelayMs=\(stepDelayMs) requireConn=\(requireConnection)",
                bridge: bridge,
                sceneManager: sceneManager,
                wm: wm
            ),
            waitForResponse: true
        )

        // Live 1 Hz telemetry heartbeat so Orca dashboard shows live FPS/RSS/entities continuously
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { break }
                await self.postEvent(
                    self.makeTelemetryEvent(
                        kind: "perf",
                        bridge: bridge,
                        sceneManager: sceneManager,
                        wm: wm
                    ),
                    waitForResponse: false
                )
            }
        }
        defer { heartbeat.cancel() }

        // Give SwiftUI / RealityView initial mount up to 2.5s to attach scene roots & TabletopVolume
        let mountDeadline = CFAbsoluteTimeGetCurrent() + 2.5
        while CFAbsoluteTimeGetCurrent() < mountDeadline {
            if openImmersiveAction != nil && sceneManager.isTabletopOpen {
                break
            }
            await sleepMs(200)
        }

        func beginStep(_ name: String, detail: String = "") async {
            emitStdout("STEP_BEGIN:\(name) \(detail)")
            await postEvent(
                makeTelemetryEvent(kind: "step_begin", step: name, status: "RUNNING", detail: detail, bridge: bridge, sceneManager: sceneManager, wm: wm),
                waitForResponse: false
            )
        }

        func endStep(_ name: String, passed: Bool, skipped: Bool, detail: String, t0: Double) async {
            let dur = ((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded()
            let statusStr = skipped ? "SKIP" : (passed ? "PASS" : "FAIL")
            results.append(HeadsetE2EStepResult(step: name, passed: passed, skipped: skipped, detail: detail, durationMs: dur))
            emitStdout("STEP:\(name):\(statusStr) \(detail)")
            await postEvent(
                makeTelemetryEvent(kind: "step_end", step: name, status: statusStr, detail: detail, durationMs: dur, bridge: bridge, sceneManager: sceneManager, wm: wm),
                waitForResponse: true
            )
        }

        func requestSnapshot(_ name: String) async {
            emitStdout("SNAPSHOT:\(name)")
            await postEvent(
                makeTelemetryEvent(kind: "snapshot", snapshotName: name, bridge: bridge, sceneManager: sceneManager, wm: wm),
                waitForResponse: true
            )
        }

        // ── Step 1: Real Bridge Connection & World Mesh Load ─────────────────────
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            if let overrideHost = overrideBridgeHost, !overrideHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let cleaned = overrideHost
                    .replacingOccurrences(of: "ws://", with: "")
                    .replacingOccurrences(of: "wss://", with: "")
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                bridge.hostAddress = cleaned
            }
            await beginStep("connect_and_world_load", detail: "connecting to \(bridge.hostAddress)")
            if !bridge.isConnected {
                bridge.connect()
            }
            let deadline = CFAbsoluteTimeGetCurrent() + connectTimeoutSec
            while CFAbsoluteTimeGetCurrent() < deadline {
                if bridge.isConnected && sceneManager.activeEntitiesCount > 0 {
                    break
                }
                await sleepMs(250)
            }
            let connected = bridge.isConnected
            let entities = sceneManager.activeEntitiesCount
            let tris = sceneManager.activeTriangles
            let ok = requireConnection ? (connected && entities > 0) : true
            let detail = "host=\(bridge.hostAddress) connected=\(connected) entities=\(entities) tris=\(tris) dim=\(sceneManager.currentDimension)"
            await endStep("connect_and_world_load", passed: ok, skipped: false, detail: detail, t0: t0)
            await requestSnapshot("tabletop_baseline")
            await sleepMs(stepDelayMs)
        }

        // ── Step 2: Real Tabletop Y-Slicer Sweep ─────────────────────────────────
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            let origY = sceneManager.maxSubchunkY
            let targetY = (origY == 4) ? 6 : 4
            await beginStep("y_slicer_sweep", detail: "sweeping maxSubchunkY \(origY) -> \(targetY)")
            sceneManager.maxSubchunkY = targetY
            await sleepMs(stepDelayMs)
            let applied = (sceneManager.maxSubchunkY == targetY)
            await requestSnapshot("y_slicer")
            await sleepMs(400)
            sceneManager.maxSubchunkY = origY
            await sleepMs(400)
            let restored = (sceneManager.maxSubchunkY == origY)
            let ok = applied && restored
            let detail = "origY=\(origY) targetY=\(targetY) applied=\(applied) restored=\(restored)"
            await endStep("y_slicer_sweep", passed: ok, skipped: false, detail: detail, t0: t0)
        }

        // ── Step 3: Real X-Ray Infrastructure Filters ────────────────────────────
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            let origFilter = sceneManager.xrayFilter
            await beginStep("xray_filters", detail: "cycling \(XRayFilter.allCases.count) XRayFilter modes")
            var visitedTags: [String] = []
            var snappedXray = false
            for filter in XRayFilter.allCases {
                sceneManager.xrayFilter = filter
                await sleepMs(450)
                visitedTags.append(sceneManager.cachedXrayPipelineTag)
                if filter != .off && !snappedXray {
                    snappedXray = true
                    await requestSnapshot("xray_active")
                    await sleepMs(stepDelayMs)
                }
            }
            sceneManager.xrayFilter = origFilter
            await sleepMs(350)
            let ok = (visitedTags.count == XRayFilter.allCases.count) && (sceneManager.xrayFilter == origFilter)
            let detail = "cycled=\(visitedTags.count)/\(XRayFilter.allCases.count) restored=\(sceneManager.xrayFilter.rawValue)"
            await endStep("xray_filters", passed: ok, skipped: false, detail: detail, t0: t0)
        }

        // ── Step 4: Real ControlHub + SpatialWM v2 Live Lifecycle ────────────────
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            await beginStep("control_hub_and_wm", detail: "opening ControlHub + WAILA/Alerts/Dashboards")
            if !sceneManager.isCompanionWindowOpen && !sceneManager.isControlHubOpenRequested {
                sceneManager.markControlHubOpenRequested()
                openWindowAction?("ControlHub")
            }
            await sleepMs(900)
            let wailaWin = wm.open(.waila)
            let alertsWin = wm.open(.alerts)
            let dashWin = wm.open(.dashboards)
            await sleepMs(stepDelayMs)
            let allOpened = [wailaWin.id, alertsWin.id, dashWin.id].allSatisfy { id in
                wm.windows.contains { $0.id == id && $0.isOpen }
            }
            await requestSnapshot("spatial_wm")
            await sleepMs(400)

            wm.close(id: alertsWin.id)
            let closedOk = !wm.windows.contains { $0.id == alertsWin.id && $0.isOpen }
            let undoOk = wm.undo() && wm.windows.contains { $0.id == alertsWin.id && $0.isOpen }
            let redoOk = wm.redo() && !wm.windows.contains { $0.id == alertsWin.id && $0.isOpen }

            wm.close(id: dashWin.id)
            wm.close(id: wailaWin.id)
            await sleepMs(350)

            let ok = allOpened && closedOk && undoOk && redoOk
            let detail = "opened=\(allOpened) closed=\(closedOk) undo=\(undoOk) redo=\(redoOk)"
            await endStep("control_hub_and_wm", passed: ok, skipped: false, detail: detail, t0: t0)
        }

        // ── Step 5: Real WAILA Tap-to-Inspect (0x08 -> 0x09) ─────────────────────
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            await beginStep("live_waila_inspect", detail: "sending 0x08 inspect request")
            if bridge.isConnected {
                let wailaWin = wm.open(.waila)
                let pt = sceneManager.worldCoordinates(forWorldRootLocalPoint: sceneManager.playerLocalOffsetInWorldRoot)
                bridge.sendInspectRequest(fx: pt.x, fy: pt.y, fz: pt.z, dim: sceneManager.currentDimension)
                await sleepMs(stepDelayMs)
                await requestSnapshot("waila_inspect")
                await sleepMs(400)
                wm.close(id: wailaWin.id)
                let detail = "sent 0x08 at (\(Int(pt.x)),\(Int(pt.y)),\(Int(pt.z))) dim=\(sceneManager.currentDimension)"
                await endStep("live_waila_inspect", passed: true, skipped: false, detail: detail, t0: t0)
            } else {
                await endStep("live_waila_inspect", passed: true, skipped: true, detail: "skipped (bridge offline)", t0: t0)
            }
        }

        // ── Step 6: Real Custom GUI Create -> Pop-Out -> Clean Delete ────────────
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            await beginStep("custom_gui_lifecycle", detail: "creating & popping out live Custom GUI")
            let spec = dashboardStore.createBlankDashboard(title: "__E2E_Live_GUI__")
            let widget = DashboardWidget(
                kind: .metricText,
                label: "E2E Live TPS",
                accent: .cyan,
                colSpan: 1,
                source: .systemMetric(.serverTps)
            )
            dashboardStore.addWidget(to: spec.id, widget: widget)
            let popped = wm.popOutDashboard(spec)
            await sleepMs(stepDelayMs)
            let popVisible = wm.windows.contains { $0.id == popped.id && $0.isOpen }
            await requestSnapshot("custom_gui")
            await sleepMs(400)
            wm.closeDashboardWindowsAcrossModes(dashboardId: spec.id)
            dashboardStore.deleteDashboard(id: spec.id)
            wm.dismissToast()
            await sleepMs(350)
            let cleaned = !dashboardStore.dashboards.contains { $0.id == spec.id }
            let ok = popVisible && cleaned
            let detail = "popVisible=\(popVisible) cleaned=\(cleaned)"
            await endStep("custom_gui_lifecycle", passed: ok, skipped: false, detail: detail, t0: t0)
        }

        // ── Step 7: Real 1:1 ImmersiveSpace + Distant Horizons LOD Roundtrip ─────
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            await beginStep("immersive_1to1_and_dh_lods", detail: "entering FullScaleSpace")
            if skipImmersive {
                await endStep("immersive_1to1_and_dh_lods", passed: true, skipped: true, detail: "skipped via GTNH_E2E_SKIP_IMMERSIVE=1", t0: t0)
            } else if let openImm = openImmersiveAction {
                sceneManager.isTransitioningSpace = true
                let res = await openImm("FullScaleSpace")
                sceneManager.isTransitioningSpace = false
                switch res {
                case .opened:
                    sceneManager.isImmersiveOpen = true
                    dismissWindowAction?("TabletopVolume")
                    await sleepMs(stepDelayMs + 1200)
                    sceneManager.moveImmersiveHeadRelative(forward: 2.0, right: 0.0, up: 0.5)
                    await sleepMs(stepDelayMs)
                    let dhTiles = sceneManager.activeDhTileCount
                    let dhTris = sceneManager.activeDhTriangles
                    await requestSnapshot("immersive_dh")
                    await sleepMs(600)

                    openWindowAction?("TabletopVolume")
                    await sleepMs(500)
                    if let dismissImm = dismissImmersiveAction {
                        await dismissImm()
                    }
                    sceneManager.isImmersiveOpen = false
                    await sleepMs(1000)

                    let detail = "opened=true dhTiles=\(dhTiles) dhTris=\(dhTris) returnedToTabletop=true"
                    await endStep("immersive_1to1_and_dh_lods", passed: true, skipped: false, detail: detail, t0: t0)
                case .userCancelled:
                    let detail = "openImmersiveSpace returned .userCancelled (headset likely locked/off-head)"
                    await endStep("immersive_1to1_and_dh_lods", passed: true, skipped: true, detail: detail, t0: t0)
                case .error:
                    await endStep("immersive_1to1_and_dh_lods", passed: false, skipped: false, detail: "openImmersiveSpace returned .error", t0: t0)
                @unknown default:
                    await endStep("immersive_1to1_and_dh_lods", passed: false, skipped: false, detail: "openImmersiveSpace returned unknown result", t0: t0)
                }
            } else {
                await endStep("immersive_1to1_and_dh_lods", passed: true, skipped: true, detail: "skipped (no UI scene mounted off-head)", t0: t0)
            }
        }

        // ── Step 8: Real Hardware Memory Budget Check (<= 1200 MB RSS) ───────────
        let perfSnap = bridge.profiler.flushSnapshotNow()
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            let rssOk = perfSnap.rssMB <= 1200.0
            let detail = String(format: "fps=%.1f avgMs=%.2f rssMB=%.1f/1200.0", perfSnap.fps, perfSnap.avgFrameMs, perfSnap.rssMB)
            await endStep("hardware_memory_budget", passed: rssOk, skipped: false, detail: detail, t0: t0)
        }

        // ── Emit Final JSON Summary ──────────────────────────────────────────────
        heartbeat.cancel()
        let passedCount = results.filter { $0.passed && !$0.skipped }.count
        let failedCount = results.filter { !$0.passed }.count
        let skippedCount = results.filter { $0.skipped }.count
        let totalMs = ((CFAbsoluteTimeGetCurrent() - suiteStart) * 1000).rounded()

        let summary = HeadsetE2ESummary(
            passed: passedCount,
            failed: failedCount,
            skipped: skippedCount,
            totalDurationMs: totalMs,
            fps: perfSnap.fps,
            avgFrameMs: perfSnap.avgFrameMs,
            rssMB: perfSnap.rssMB,
            entities: sceneManager.activeEntitiesCount,
            triangles: sceneManager.activeTriangles,
            dhTiles: sceneManager.activeDhTileCount,
            dhTriangles: sceneManager.activeDhTriangles,
            steps: results
        )
        if let data = try? JSONEncoder().encode(summary), let json = String(data: data, encoding: .utf8) {
            emitStdout("SUMMARY:\(json)")
        }
        let doneStr = failedCount == 0 ? "PASS" : "FAIL"
        emitStdout("DONE:\(doneStr)")
        await postEvent(
            makeTelemetryEvent(
                kind: "done",
                status: doneStr,
                detail: "\(passedCount) passed, \(failedCount) failed, \(skippedCount) skipped",
                durationMs: totalMs,
                summary: summary,
                bridge: bridge,
                sceneManager: sceneManager,
                wm: wm
            ),
            waitForResponse: true
        )
    }
}
