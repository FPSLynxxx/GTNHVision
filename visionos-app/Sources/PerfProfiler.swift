import Foundation
import MachO
import Darwin
import QuartzCore

struct ClientPerfSnapshot: Codable, Equatable {
    let timestampMs: Int64
    let fps: Double
    let avgFrameMs: Double
    let p95FrameMs: Double
    let maxFrameMs: Double
    let rssMB: Double
    let activeMeshes: Int
    let activeTriangles: Int
    let pendingMeshes: Int
    let mode: String
    let xrayFilter: String
    let maxY: Int
    let thermalState: String
}

@MainActor
final class PerfProfiler: ObservableObject {
    @Published var fps: Double = 0
    @Published var avgFrameMs: Double = 0
    @Published var p95FrameMs: Double = 0
    @Published var rssMB: Double = 0
    @Published var thermalState: String = "nominal"

    private var frameSamplesMs: [Double] = []
    private var lastPublishTime: TimeInterval = 0
    private var lastSnapshotMeta: (Int, Int, Int, Bool, String, Int) = (0, 0, 0, false, "All", 256)
    private var heartbeatTimer: Timer?
    private var onSnapshot: ((ClientPerfSnapshot) -> Void)?

    // Safe under Swift 5.9 (`Timer.invalidate()` is thread-safe; revisit with nonisolated storage if adopting Swift 6 strict concurrency).
    deinit {
        heartbeatTimer?.invalidate()
    }

    func configure(onSnapshot: @escaping (ClientPerfSnapshot) -> Void) {
        self.onSnapshot = onSnapshot
        heartbeatTimer?.invalidate()
        // Always-on 1 Hz telemetry heartbeat even if RealityKit SceneEvents.Update pauses
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.publishIfDue(force: true)
            }
        }
    }

    /// Called from RealityKit `SceneEvents.Update` at render rate (up to 90 Hz).
    func recordFrame(
        deltaTime: TimeInterval,
        activeMeshes: Int,
        activeTriangles: Int,
        pendingMeshes: Int,
        isImmersive: Bool,
        xrayFilter: String,
        maxY: Int
    ) {
        if deltaTime > 0.0001 && deltaTime < 1.0 {
            frameSamplesMs.append(deltaTime * 1000.0)
            if frameSamplesMs.count > 180 {
                frameSamplesMs.removeFirst(frameSamplesMs.count - 180)
            }
        }
        lastSnapshotMeta = (activeMeshes, activeTriangles, pendingMeshes, isImmersive, xrayFilter, maxY)
        publishIfDue(force: false)
    }

    /// Pure rolling frame-time statistics helper (100% deterministic for unit tests).
    static func computeFrameStats(samplesMs: [Double]) -> (fps: Double, avgMs: Double, p95Ms: Double, maxMs: Double) {
        let count = samplesMs.count
        guard count > 0 else { return (0, 0, 0, 0) }
        let sorted = samplesMs.sorted()
        let total = sorted.reduce(0.0, +)
        let avgMs = total / Double(count)
        let p95Idx = min(count - 1, Int(Double(count) * 0.95))
        let p95Ms = sorted[p95Idx]
        let maxMs = sorted[count - 1]
        let computedFps = avgMs > 0.001 ? min(120.0, 1000.0 / avgMs) : 0.0
        return (computedFps, avgMs, p95Ms, maxMs)
    }

    /// Deterministic snapshot flush seam for unit tests (bypasses wall-clock throttle while exercising full snapshot generation).
    @discardableResult
    func flushSnapshotNow() -> ClientPerfSnapshot {
        lastPublishTime = 0
        var produced: ClientPerfSnapshot?
        let previous = onSnapshot
        onSnapshot = { snap in
            produced = snap
            previous?(snap)
        }
        publishIfDue(force: true)
        onSnapshot = previous
        return produced ?? ClientPerfSnapshot(
            timestampMs: Int64(Date().timeIntervalSince1970 * 1000.0),
            fps: 0, avgFrameMs: 0, p95FrameMs: 0, maxFrameMs: 0, rssMB: 0,
            activeMeshes: lastSnapshotMeta.0, activeTriangles: lastSnapshotMeta.1,
            pendingMeshes: lastSnapshotMeta.2, mode: lastSnapshotMeta.3 ? "immersive" : "diorama",
            xrayFilter: lastSnapshotMeta.4, maxY: lastSnapshotMeta.5,
            thermalState: Self.currentThermalStateString()
        )
    }

    var bufferedSampleCount: Int { frameSamplesMs.count }

    private func publishIfDue(force: Bool) {
        let now = CACurrentMediaTime()
        if !force && now - lastPublishTime < 1.0 {
            return
        }
        if force && now - lastPublishTime < 0.9 {
            return
        }
        lastPublishTime = now
        let (activeMeshes, activeTriangles, pendingMeshes, isImmersive, xrayFilter, maxY) = lastSnapshotMeta

        let (computedFps, avgMs, p95Ms, maxMs) = Self.computeFrameStats(samplesMs: frameSamplesMs)
        frameSamplesMs.removeAll(keepingCapacity: true)

        let memMB = Self.currentRssMB()
        let therm = Self.currentThermalStateString()

        if abs(fps - computedFps) >= 0.2 { fps = computedFps }
        if abs(avgFrameMs - avgMs) >= 0.1 { avgFrameMs = avgMs }
        if abs(p95FrameMs - p95Ms) >= 0.1 { p95FrameMs = p95Ms }
        if abs(rssMB - memMB) >= 0.5 { rssMB = memMB }
        if thermalState != therm { thermalState = therm }

        let snap = ClientPerfSnapshot(
            timestampMs: Int64(Date().timeIntervalSince1970 * 1000.0),
            fps: (computedFps * 10).rounded() / 10,
            avgFrameMs: (avgMs * 100).rounded() / 100,
            p95FrameMs: (p95Ms * 100).rounded() / 100,
            maxFrameMs: (maxMs * 100).rounded() / 100,
            rssMB: (memMB * 10).rounded() / 10,
            activeMeshes: activeMeshes,
            activeTriangles: activeTriangles,
            pendingMeshes: pendingMeshes,
            mode: isImmersive ? "immersive" : "diorama",
            xrayFilter: xrayFilter,
            maxY: maxY,
            thermalState: therm
        )
        onSnapshot?(snap)
    }

    private static func currentThermalStateString() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private static func currentRssMB() -> Double {
        // Prefer task_vm_info.phys_footprint (includes Metal GPU/IOSurface memory on Apple Silicon)
        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let vmErr: kern_return_t = withUnsafeMutablePointer(to: &vmInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        if vmErr == KERN_SUCCESS && vmInfo.phys_footprint > 0 {
            return Double(vmInfo.phys_footprint) / (1024.0 * 1024.0)
        }
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }
}
