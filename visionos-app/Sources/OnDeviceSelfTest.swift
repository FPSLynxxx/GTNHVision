import Foundation
import Metal
import RealityKit
import UIKit

struct SelfTestCheckResult: Codable {
    let name: String
    let passed: Bool
    let detail: String
}

struct SelfTestReport: Codable {
    let selfTestReport: Bool
    let passed: Int
    let failed: Int
    let durationMs: Double
    let gpuName: String
    let checks: [SelfTestCheckResult]
}

/// Tier C: On-device Apple Vision Pro (M2) self-test runner triggered remotely via `0x09 {"runSelfTest":true}`.
/// Exercises live Metal GPU, LowLevelTexture blit, WMStore pop-out/undo/close lifecycle, CustomDashboardStore
/// 60-sample sparkline ring buffer, and SceneManager active dimension state without disturbing user data.
@MainActor
enum OnDeviceSelfTest {
    static func run(
        bridge: BridgeClient,
        sceneManager: SceneManager,
        wm: WMStore,
        dashboardStore: CustomDashboardStore
    ) {
        _ = wm
        _ = dashboardStore
        Task { @MainActor in
            let start = CFAbsoluteTimeGetCurrent()
            var checks: [SelfTestCheckResult] = []
            let gpuName = MTLCreateSystemDefaultDevice()?.name ?? "Unknown"

            // 1. Metal M2 Device & Command Queue Check
            if let dev = MTLCreateSystemDefaultDevice(), let queue = dev.makeCommandQueue() {
                checks.append(SelfTestCheckResult(
                    name: "metal_device_ready",
                    passed: true,
                    detail: "GPU=\(dev.name), queue=\(queue.label ?? "ok")"
                ))
            } else {
                checks.append(SelfTestCheckResult(
                    name: "metal_device_ready",
                    passed: false,
                    detail: "MTLCreateSystemDefaultDevice() unavailable"
                ))
            }

            // 2. Off-main-thread CGContext rasterization + @MainActor LowLevelTexture Metal Blit Smoke Test
            let texOk: (Bool, String) = await runAsyncMetalBlitCheck()
            checks.append(SelfTestCheckResult(name: "low_level_texture_blit", passed: texOk.0, detail: texOk.1))

            // 3. SpatialWM v2 Pop-Out, Undo/Redo & Close Lifecycle (Strictly Isolated Ephemeral Instance)
            let testWM = WMStore(ephemeral: true)
            let tempSpec = CustomDashboardSpec(id: "__selftest_dash__", title: "SelfTest GUI", icon: "bolt.fill", widgets: [])
            let popped = testWM.popOutDashboard(tempSpec)
            let opened = testWM.windows.contains { $0.payload.dashboardId == tempSpec.id && $0.isOpen }
            _ = testWM.popOutDashboard(tempSpec)
            let uniqueCount = testWM.windows.filter { $0.payload.dashboardId == tempSpec.id }.count
            testWM.close(id: popped.id)
            let closedCleanly = !testWM.windows.contains { $0.payload.dashboardId == tempSpec.id && $0.isOpen }
            let undoRestored = testWM.undo() && testWM.windows.contains { $0.payload.dashboardId == tempSpec.id && $0.isOpen }
            checks.append(SelfTestCheckResult(
                name: "window_manager_popout_lifecycle",
                passed: opened && uniqueCount == 1 && closedCleanly && undoRestored,
                detail: "opened=\(opened), unique=\(uniqueCount), closed=\(closedCleanly), undo=\(undoRestored)"
            ))

            // 4. CustomDashboardStore Manual Block Binding + 60-Sample Sparkline Cap (Isolated Ephemeral Instance)
            let testStore = CustomDashboardStore(ephemeral: true)
            let tempDash = testStore.createBlankDashboard(title: "__SelfTest__")
            let tempWidget = DashboardWidget(
                kind: .graph,
                label: "SelfTest EU/t",
                accent: .cyan,
                colSpan: 2,
                source: .worldBlock(x: -99999, y: 64, z: -99999, blockName: "SelfTest LSC", field: .energyRate)
            )
            testStore.addWidget(to: tempDash.id, widget: tempWidget)
            let registered = testStore.allAssignedBlockCoords.contains { $0.x == -99999 && $0.z == -99999 }
            for i in 1...65 {
                testStore.recordPolledBlockMetrics([
                    AssignedBlockMetric(
                        x: -99999, y: 64, z: -99999, name: "SelfTest LSC", status: "Running",
                        progress: nil, progressText: nil,
                        euStored: "1G", euCapacity: "2G", euStoredNum: 1_000_000_000, euCapacityNum: 2_000_000_000, euPercent: 50.0,
                        euRate: "+\(i)", euRateNum: Double(i),
                        fluidName: nil, fluidStored: nil, fluidCapacity: nil, fluidPercent: nil,
                        itemName: nil, itemCount: nil, itemCapacity: nil, drawerSlots: nil
                    )
                ])
            }
            let histCount = testStore.histories[tempWidget.id]?.count ?? 0
            testStore.deleteDashboard(id: tempDash.id)
            let pruned = testStore.histories[tempWidget.id] == nil
            checks.append(SelfTestCheckResult(
                name: "dashboard_store_manual_poll_ringbuf",
                passed: registered && histCount == 60 && pruned,
                detail: "registered=\(registered), histCount=\(histCount)/60, pruned=\(pruned)"
            ))

            // 5. SceneManager Active State & Dimension Tracking
            let dimOk = !sceneManager.dimensionName.isEmpty
            checks.append(SelfTestCheckResult(
                name: "scene_manager_dimension_state",
                passed: dimOk,
                detail: "dim=\(sceneManager.currentDimension) (\(sceneManager.dimensionName)), meshes=\(sceneManager.activeEntitiesCount), tris=\(sceneManager.activeTriangles)"
            ))

            let passedCount = checks.filter { $0.passed }.count
            let failedCount = checks.count - passedCount
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            let report = SelfTestReport(
                selfTestReport: true,
                passed: passedCount,
                failed: failedCount,
                durationMs: (elapsedMs * 10.0).rounded() / 10.0,
                gpuName: gpuName,
                checks: checks
            )
            bridge.sendSelfTestReport(report)
        }
    }

    /// Off-main-thread 32×32 RGBA `CGContext` smoke rasterizer returning a `Sendable` pixel buffer.
    nonisolated private static func rasterizeSmokeTestRgbaPixels() async -> [UInt8]? {
        let width = 32
        let height = 32
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ok: Bool = pixels.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                      space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.setFillColor(red: 0, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return ctx.makeImage() != nil
        }
        return ok ? pixels : nil
    }

    /// Runs `CGContext` rasterization off-main and performs `@MainActor` `LowLevelTexture` + `MTLBlitCommandEncoder` upload.
    private static func runAsyncMetalBlitCheck() async -> (Bool, String) {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            return (false, "No Metal device")
        }
        guard let pixels = await rasterizeSmokeTestRgbaPixels() else {
            return (false, "CGContext premultipliedLast or makeImage() failed")
        }
        let desc = LowLevelTexture.Descriptor(
            textureType: .type2D,
            pixelFormat: .rgba8Unorm,
            width: 32,
            height: 32,
            depth: 1,
            mipmapLevelCount: 1,
            textureUsage: [.shaderRead]
        )
        do {
            let llt = try LowLevelTexture(descriptor: desc)
            let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm, width: 32, height: 32, mipmapped: false
            )
            srcDesc.storageMode = .shared
            guard let srcTex = dev.makeTexture(descriptor: srcDesc),
                  let cmdBuf = queue.makeCommandBuffer(),
                  let blit = cmdBuf.makeBlitCommandEncoder() else {
                return (false, "Failed to allocate staging texture or blit encoder")
            }
            pixels.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                srcTex.replace(
                    region: MTLRegionMake2D(0, 0, 32, 32),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: 32 * 4
                )
            }
            let dstTex = llt.replace(using: cmdBuf)
            blit.copy(
                from: srcTex, sourceSlice: 0, sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: 32, height: 32, depth: 1),
                to: dstTex, destinationSlice: 0, destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
            )
            blit.endEncoding()
            return await withCheckedContinuation { continuation in
                cmdBuf.addCompletedHandler { buf in
                    continuation.resume(returning: (buf.error == nil, buf.error?.localizedDescription ?? "32x32 MTLBlit OK"))
                }
                cmdBuf.commit()
            }
        } catch {
            return (false, "LowLevelTexture error: \(error.localizedDescription)")
        }
    }
}
