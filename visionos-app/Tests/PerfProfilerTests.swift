import XCTest
@testable import GTNHVision

@MainActor
final class PerfProfilerTests: XCTestCase {

    func testComputeFrameStatsEmptySteadySkewedAndFpsCap() {
        let empty = PerfProfiler.computeFrameStats(samplesMs: [])
        XCTAssertEqual(empty.fps, 0)
        XCTAssertEqual(empty.avgMs, 0)
        XCTAssertEqual(empty.p95Ms, 0)
        XCTAssertEqual(empty.maxMs, 0)

        // Steady 90 fps (~11.111 ms/frame)
        let steady90 = Array(repeating: 1000.0 / 90.0, count: 90)
        let s90 = PerfProfiler.computeFrameStats(samplesMs: steady90)
        XCTAssertEqual(s90.fps, 90.0, accuracy: 0.05)
        XCTAssertEqual(s90.avgMs, 11.111, accuracy: 0.02)
        XCTAssertEqual(s90.p95Ms, 11.111, accuracy: 0.02)
        XCTAssertEqual(s90.maxMs, 11.111, accuracy: 0.02)

        // Skewed distribution: 19 frames at 10ms + 1 spike at 40ms -> p95=40, max=40, avg=11.5
        var skewed = Array(repeating: 10.0, count: 19)
        skewed.append(40.0)
        let sk = PerfProfiler.computeFrameStats(samplesMs: skewed)
        XCTAssertEqual(sk.avgMs, 11.5, accuracy: 0.001)
        XCTAssertEqual(sk.p95Ms, 40.0, accuracy: 0.001)
        XCTAssertEqual(sk.maxMs, 40.0, accuracy: 0.001)

        // Ultra-fast sub-1ms frames cap cleanly at 120.0 FPS
        let fast = PerfProfiler.computeFrameStats(samplesMs: [2.0, 2.0, 2.0])
        XCTAssertEqual(fast.fps, 120.0, accuracy: 0.001)
    }

    func testRecordFrameFilteringRollingCapAndSnapshotGeneration() throws {
        let profiler = PerfProfiler()
        var callbackSnap: ClientPerfSnapshot?
        profiler.configure { snap in
            callbackSnap = snap
        }

        // Prime lastPublishTime so recordFrame won't auto-flush mid-loop
        _ = profiler.flushSnapshotNow()
        callbackSnap = nil

        // Out-of-range deltaTime values (<= 0.0001 or >= 1.0) must be ignored
        profiler.recordFrame(deltaTime: 0.0, activeMeshes: 1, activeTriangles: 100, pendingMeshes: 0, isImmersive: false, xrayFilter: "All", maxY: 256)
        profiler.recordFrame(deltaTime: -0.02, activeMeshes: 1, activeTriangles: 100, pendingMeshes: 0, isImmersive: false, xrayFilter: "All", maxY: 256)
        profiler.recordFrame(deltaTime: 1.5, activeMeshes: 1, activeTriangles: 100, pendingMeshes: 0, isImmersive: false, xrayFilter: "All", maxY: 256)
        XCTAssertEqual(profiler.bufferedSampleCount, 0)

        // Feed 210 valid frames -> rolling buffer MUST cap at 180 samples
        for i in 0..<210 {
            let dt = (i == 209) ? 0.020 : (1.0 / 90.0)
            profiler.recordFrame(
                deltaTime: dt,
                activeMeshes: 42,
                activeTriangles: 120_000,
                pendingMeshes: 3,
                isImmersive: true,
                xrayFilter: "EU Power|stock-mtlx",
                maxY: 128
            )
        }
        XCTAssertEqual(profiler.bufferedSampleCount, 180)

        // Deterministic snapshot flush validates metrics, callback delivery, buffer reset & JSON encoding
        let snap = profiler.flushSnapshotNow()
        XCTAssertEqual(profiler.bufferedSampleCount, 0)
        XCTAssertEqual(callbackSnap, snap)
        XCTAssertGreaterThan(snap.fps, 85.0)
        XCTAssertLessThanOrEqual(snap.fps, 91.0)
        XCTAssertEqual(snap.maxFrameMs, 20.0, accuracy: 0.05)
        XCTAssertEqual(snap.activeMeshes, 42)
        XCTAssertEqual(snap.activeTriangles, 120_000)
        XCTAssertEqual(snap.pendingMeshes, 3)
        XCTAssertEqual(snap.mode, "immersive")
        XCTAssertEqual(snap.xrayFilter, "EU Power|stock-mtlx")
        XCTAssertEqual(snap.maxY, 128)
        XCTAssertFalse(snap.thermalState.isEmpty)

        // JSON round-trip preserves exact `rssMB` key
        let jsonData = try JSONEncoder().encode(snap)
        let jsonStr = String(data: jsonData, encoding: .utf8) ?? ""
        XCTAssertTrue(jsonStr.contains("\"rssMB\""))
        XCTAssertEqual(try JSONDecoder().decode(ClientPerfSnapshot.self, from: jsonData), snap)
    }

    func testFovFrustumCullingInsideBehindAndSides() {
        let frustum = SceneManager.FovFrustum.make(
            camLocal: SIMD3<Float>(0, 0, 0),
            fwdLocal: SIMD3<Float>(0, 0, -1),
            rightLocal: SIMD3<Float>(1, 0, 0),
            upLocal: SIMD3<Float>(0, 1, 0)
        )
        // Straight ahead (including 8 km far horizon!) MUST stay visible — zero distance culling!
        XCTAssertTrue(frustum.intersects(minP: SIMD3<Float>(-32, -16, -200), maxP: SIMD3<Float>(32, 64, -100)))
        XCTAssertTrue(frustum.intersects(minP: SIMD3<Float>(-500, 0, -8500), maxP: SIMD3<Float>(500, 256, -7500)))
        // Within 16m behind-head safety bubble MUST stay visible (zero shoulder/feet blink on fast turns)
        XCTAssertTrue(frustum.intersects(minP: SIMD3<Float>(-8, -8, 0), maxP: SIMD3<Float>(8, 8, 12)))
        // Strictly behind camera (> 16m behind) MUST be culled
        XCTAssertFalse(frustum.intersects(minP: SIMD3<Float>(-64, 0, 40), maxP: SIMD3<Float>(64, 128, 168)))
        // Far to the right / left outside 136-degree FoV MUST be culled
        XCTAssertFalse(frustum.intersects(minP: SIMD3<Float>(400, 0, -32), maxP: SIMD3<Float>(528, 128, 32)))
        XCTAssertFalse(frustum.intersects(minP: SIMD3<Float>(-528, 0, -32), maxP: SIMD3<Float>(-400, 128, 32)))
        // Far overhead / underfoot outside 124-degree vertical FoV MUST be culled
        XCTAssertFalse(frustum.intersects(minP: SIMD3<Float>(-32, 300, -32), maxP: SIMD3<Float>(32, 400, 32)))
        XCTAssertFalse(frustum.intersects(minP: SIMD3<Float>(-32, -400, -32), maxP: SIMD3<Float>(32, -300, 32)))
    }
}
