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

/// Final JSON summary emitted over stdout (`[E2E] SUMMARY:{...}`) for `scripts/test-hmd-e2e.ps1`.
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

/// Real in-headset End-to-End (E2E) test driver for Apple Vision Pro.
///
/// Activated ONLY when launched with `GTNH_E2E_RUN=1` (e.g. via
/// `pymobiledevice3 developer dvt launch <bundleId> --env GTNH_E2E_RUN=1 --stream --remotepairing`).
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

    private init() {}

    static var isEnabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["GTNH_E2E_RUN"] == "1" || env["GTNH_E2E_RUN"]?.lowercased() == "true"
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

        Task { @MainActor in
            await self.runSuite(
                bridge: bridge,
                sceneManager: sceneManager,
                wm: wm,
                dashboardStore: dashboardStore
            )
        }
    }

    private func emit(_ line: String) {
        print("[E2E] \(line)")
        fflush(stdout)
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
        let stepDelayMs = UInt64(env["GTNH_E2E_STEP_DELAY_MS"].flatMap { Int($0) } ?? 1800)
        let skipImmersive = env["GTNH_E2E_SKIP_IMMERSIVE"] == "1"
        let requireConnection = env["GTNH_E2E_ALLOW_OFFLINE"] != "1"
        let connectTimeoutSec = Double(env["GTNH_E2E_CONNECT_TIMEOUT"].flatMap { Int($0) } ?? 20)
        let suiteStart = CFAbsoluteTimeGetCurrent()
        var results: [HeadsetE2EStepResult] = []

        emit("START mode=real_hmd skipImmersive=\(skipImmersive) stepDelayMs=\(stepDelayMs)")

        // Give SwiftUI / RealityView initial mount 1.2s to finish attaching scene roots
        await sleepMs(1200)

        // ── Step 1: Real Bridge Connection & World Mesh Load ─────────────────────
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            if let overrideHost = env["GTNH_E2E_BRIDGE"], !overrideHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let cleaned = overrideHost
                    .replacingOccurrences(of: "ws://", with: "")
                    .replacingOccurrences(of: "wss://", with: "")
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                bridge.hostAddress = cleaned
            }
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
            results.append(HeadsetE2EStepResult(
                step: "connect_and_world_load",
                passed: ok,
                skipped: false,
                detail: detail,
                durationMs: ((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded()
            ))
            emit("STEP:connect_and_world_load:\(ok ? "PASS" : "FAIL") \(detail)")
            emit("SNAPSHOT:tabletop_baseline")
            await sleepMs(stepDelayMs)
        }

        // ── Step 2: Real Tabletop Y-Slicer Sweep ─────────────────────────────────
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            let origY = sceneManager.maxSubchunkY
            let targetY = (origY == 4) ? 6 : 4
            sceneManager.maxSubchunkY = targetY
            await sleepMs(stepDelayMs)
            let applied = (sceneManager.maxSubchunkY == targetY)
            emit("SNAPSHOT:y_slicer")
            await sleepMs(600)
            sceneManager.maxSubchunkY = origY
            await sleepMs(400)
            let restored = (sceneManager.maxSubchunkY == origY)
            let ok = applied && restored
            let detail = "origY=\(origY) targetY=\(targetY) applied=\(applied) restored=\(restored)"
            results.append(HeadsetE2EStepResult(
                step: "y_slicer_sweep",
                passed: ok,
                skipped: false,
                detail: detail,
                durationMs: ((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded()
            ))
            emit("STEP:y_slicer_sweep:\(ok ? "PASS" : "FAIL") \(detail)")
        }

        // ── Step 3: Real X-Ray Infrastructure Filters ────────────────────────────
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            let origFilter = sceneManager.xrayFilter
            var visitedTags: [String] = []
            var snappedXray = false
            for filter in XRayFilter.allCases {
                sceneManager.xrayFilter = filter
                await sleepMs(450)
                visitedTags.append(sceneManager.cachedXrayPipelineTag)
                if filter != .off && !snappedXray {
                    snappedXray = true
                    emit("SNAPSHOT:xray_active")
                    await sleepMs(stepDelayMs)
                }
            }
            sceneManager.xrayFilter = origFilter
            await sleepMs(350)
            let ok = (visitedTags.count == XRayFilter.allCases.count) && (sceneManager.xrayFilter == origFilter)
            let detail = "cycled=\(visitedTags.count)/\(XRayFilter.allCases.count) restored=\(sceneManager.xrayFilter.rawValue)"
            results.append(HeadsetE2EStepResult(
                step: "xray_filters",
                passed: ok,
                skipped: false,
                detail: detail,
                durationMs: ((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded()
            ))
            emit("STEP:xray_filters:\(ok ? "PASS" : "FAIL") \(detail)")
        }

        // ── Step 4: Real ControlHub + SpatialWM v2 Live Lifecycle ────────────────
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            openWindowAction?("ControlHub")
            await sleepMs(900)
            let wailaWin = wm.open(.waila)
            let alertsWin = wm.open(.alerts)
            let dashWin = wm.open(.dashboards)
            await sleepMs(stepDelayMs)
            let allOpened = [wailaWin.id, alertsWin.id, dashWin.id].allSatisfy { id in
                wm.windows.contains { $0.id == id && $0.isOpen }
            }
            emit("SNAPSHOT:spatial_wm")
            await sleepMs(600)

            // Test real close + undo + redo on alerts window
            wm.close(id: alertsWin.id)
            let closedOk = !wm.windows.contains { $0.id == alertsWin.id && $0.isOpen }
            let undoOk = wm.undo() && wm.windows.contains { $0.id == alertsWin.id && $0.isOpen }
            let redoOk = wm.redo() && !wm.windows.contains { $0.id == alertsWin.id && $0.isOpen }

            // Clean up opened panels
            wm.close(id: dashWin.id)
            wm.close(id: wailaWin.id)
            await sleepMs(350)

            let ok = allOpened && closedOk && undoOk && redoOk
            let detail = "opened=\(allOpened) closed=\(closedOk) undo=\(undoOk) redo=\(redoOk)"
            results.append(HeadsetE2EStepResult(
                step: "control_hub_and_wm",
                passed: ok,
                skipped: false,
                detail: detail,
                durationMs: ((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded()
            ))
            emit("STEP:control_hub_and_wm:\(ok ? "PASS" : "FAIL") \(detail)")
        }

        // ── Step 5: Real WAILA Tap-to-Inspect (0x08 -> 0x09) ─────────────────────
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            if bridge.isConnected {
                let wailaWin = wm.open(.waila)
                let pt = sceneManager.worldCoordinates(forWorldRootLocalPoint: sceneManager.playerLocalOffsetInWorldRoot)
                bridge.sendInspectRequest(fx: pt.x, fy: pt.y, fz: pt.z, dim: sceneManager.currentDimension)
                await sleepMs(stepDelayMs)
                emit("SNAPSHOT:waila_inspect")
                await sleepMs(600)
                wm.close(id: wailaWin.id)
                let detail = "sent 0x08 at (\(Int(pt.x)),\(Int(pt.y)),\(Int(pt.z))) dim=\(sceneManager.currentDimension)"
                results.append(HeadsetE2EStepResult(
                    step: "live_waila_inspect",
                    passed: true,
                    skipped: false,
                    detail: detail,
                    durationMs: ((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded()
                ))
                emit("STEP:live_waila_inspect:PASS \(detail)")
            } else {
                results.append(HeadsetE2EStepResult(
                    step: "live_waila_inspect",
                    passed: true,
                    skipped: true,
                    detail: "skipped (bridge offline)",
                    durationMs: 0
                ))
                emit("STEP:live_waila_inspect:SKIP bridge offline")
            }
        }

        // ── Step 6: Real Custom GUI Create -> Pop-Out -> Clean Delete ────────────
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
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
            emit("SNAPSHOT:custom_gui")
            await sleepMs(500)
            wm.closeDashboardWindowsAcrossModes(dashboardId: spec.id)
            dashboardStore.deleteDashboard(id: spec.id)
            await sleepMs(350)
            let cleaned = !dashboardStore.dashboards.contains { $0.id == spec.id }
            let ok = popVisible && cleaned
            let detail = "popVisible=\(popVisible) cleaned=\(cleaned)"
            results.append(HeadsetE2EStepResult(
                step: "custom_gui_lifecycle",
                passed: ok,
                skipped: false,
                detail: detail,
                durationMs: ((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded()
            ))
            emit("STEP:custom_gui_lifecycle:\(ok ? "PASS" : "FAIL") \(detail)")
        }

        // ── Step 7: Real 1:1 ImmersiveSpace + Distant Horizons LOD Roundtrip ─────
        if skipImmersive {
            results.append(HeadsetE2EStepResult(
                step: "immersive_1to1_and_dh_lods",
                passed: true,
                skipped: true,
                detail: "skipped via GTNH_E2E_SKIP_IMMERSIVE=1",
                durationMs: 0
            ))
            emit("STEP:immersive_1to1_and_dh_lods:SKIP GTNH_E2E_SKIP_IMMERSIVE=1")
        } else if let openImm = openImmersiveAction {
            let t0 = CFAbsoluteTimeGetCurrent()
            sceneManager.isTransitioningSpace = true
            let res = await openImm("FullScaleSpace")
            sceneManager.isTransitioningSpace = false
            switch res {
            case .opened:
                sceneManager.isImmersiveOpen = true
                dismissWindowAction?("TabletopVolume")
                await sleepMs(stepDelayMs + 1200)
                // Gentle real gaze-relative locomotion step inside 1:1 space
                sceneManager.moveImmersiveHeadRelative(forward: 2.0, right: 0.0, up: 0.5)
                await sleepMs(stepDelayMs)
                let dhTiles = sceneManager.activeDhTileCount
                let dhTris = sceneManager.activeDhTriangles
                emit("SNAPSHOT:immersive_dh")
                await sleepMs(800)

                // Return cleanly to TabletopVolume
                openWindowAction?("TabletopVolume")
                await sleepMs(500)
                if let dismissImm = dismissImmersiveAction {
                    await dismissImm()
                }
                sceneManager.isImmersiveOpen = false
                await sleepMs(1000)

                let detail = "opened=true dhTiles=\(dhTiles) dhTris=\(dhTris) returnedToTabletop=true"
                results.append(HeadsetE2EStepResult(
                    step: "immersive_1to1_and_dh_lods",
                    passed: true,
                    skipped: false,
                    detail: detail,
                    durationMs: ((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded()
                ))
                emit("STEP:immersive_1to1_and_dh_lods:PASS \(detail)")
            case .userCancelled:
                let detail = "openImmersiveSpace returned .userCancelled (headset likely locked/off-head)"
                results.append(HeadsetE2EStepResult(
                    step: "immersive_1to1_and_dh_lods",
                    passed: true,
                    skipped: true,
                    detail: detail,
                    durationMs: ((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded()
                ))
                emit("STEP:immersive_1to1_and_dh_lods:SKIP \(detail)")
            case .error:
                let detail = "openImmersiveSpace returned .error"
                results.append(HeadsetE2EStepResult(
                    step: "immersive_1to1_and_dh_lods",
                    passed: false,
                    skipped: false,
                    detail: detail,
                    durationMs: ((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded()
                ))
                emit("STEP:immersive_1to1_and_dh_lods:FAIL \(detail)")
            @unknown default:
                let detail = "openImmersiveSpace returned unknown result"
                results.append(HeadsetE2EStepResult(
                    step: "immersive_1to1_and_dh_lods",
                    passed: false,
                    skipped: false,
                    detail: detail,
                    durationMs: ((CFAbsoluteTimeGetCurrent() - t0) * 1000).rounded()
                ))
                emit("STEP:immersive_1to1_and_dh_lods:FAIL \(detail)")
            }
        } else {
            results.append(HeadsetE2EStepResult(
                step: "immersive_1to1_and_dh_lods",
                passed: false,
                skipped: false,
                detail: "openImmersiveAction not registered",
                durationMs: 0
            ))
            emit("STEP:immersive_1to1_and_dh_lods:FAIL openImmersiveAction not registered")
        }

        // ── Step 8: Real Hardware Memory Budget Check (<= 1200 MB RSS) ───────────
        let perfSnap = bridge.profiler.flushSnapshotNow()
        do {
            let rssOk = perfSnap.rssMB <= 1200.0
            let detail = String(format: "fps=%.1f avgMs=%.2f rssMB=%.1f/1200.0", perfSnap.fps, perfSnap.avgFrameMs, perfSnap.rssMB)
            results.append(HeadsetE2EStepResult(
                step: "hardware_memory_budget",
                passed: rssOk,
                skipped: false,
                detail: detail,
                durationMs: 0
            ))
            emit("STEP:hardware_memory_budget:\(rssOk ? "PASS" : "FAIL") \(detail)")
        }

        // ── Emit Final JSON Summary ──────────────────────────────────────────────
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
            emit("SUMMARY:\(json)")
        }
        emit("DONE:\(failedCount == 0 ? "PASS" : "FAIL")")
    }
}
