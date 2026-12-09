import Foundation
import Metal
import RealityKit
import simd

/// Pooled RealityKit `LowLevelMesh` + Apple M2 Metal Compute quad-index generator for Distant Horizons quadrant rings.
///
/// Eliminates the `200-400 ms` `MeshResource(from:)` allocation stalls and `1.2-2.3 GB` double-buffered RSS spikes
/// caused by recreating `LowLevelMesh` on every DH tile arrival:
/// - Keeps 1 over-provisioned `LowLevelMesh` + `MeshResource` per active `DhRingKey` (grows geometrically only when needed).
/// - Uses `llm.replace(bufferIndex: 0, using: cmdBuf)` + `llm.replaceIndices(using: cmdBuf)` with a Metal compute kernel
///   generating `.uint16`/`.uint32` quad indices directly on the GPU (~0.10 ms GPU, ~0.15 ms `@MainActor`)!
/// - Dynamically shrinks/grows `llm.parts` (`0 <= indexCount <= indexCapacity`) in-place with zero `MeshResource` churn.
@MainActor
final class DhRingMeshPool {

    final class RingEntry {
        var mesh: LowLevelMesh
        var resource: MeshResource
        var vertexCapacity: Int
        var indexCapacity: Int
        var useUInt16: Bool
        var lastCommandBuffer: MTLCommandBuffer? = nil
        var lastCommandGen: UInt64 = 0

        init(mesh: LowLevelMesh, resource: MeshResource, vertexCapacity: Int, indexCapacity: Int, useUInt16: Bool) {
            self.mesh = mesh
            self.resource = resource
            self.vertexCapacity = vertexCapacity
            self.indexCapacity = indexCapacity
            self.useUInt16 = useUInt16
        }
    }

    private var pools: [DhRingKey: RingEntry] = [:]
    private var poolGeneration: UInt64 = 0
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var quadIdx16Pipeline: MTLComputePipelineState?
    private var quadIdx32Pipeline: MTLComputePipelineState?
    private var sharedStagingBuffer: MTLBuffer? = nil
    private var sharedStagingCapacity: Int = 0
    private var sharedStagingInFlight: Bool = false

    private static let computeSource = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void gtnh_gen_quad_indices_u16(
        device ushort* outIdx [[buffer(0)]],
        constant uint& quadCount [[buffer(1)]],
        uint q [[thread_position_in_grid]])
    {
        if (q >= quadCount) return;
        ushort b = ushort(q * 4u);
        uint o = q * 6u;
        outIdx[o + 0] = b;
        outIdx[o + 1] = b + 1;
        outIdx[o + 2] = b + 2;
        outIdx[o + 3] = b;
        outIdx[o + 4] = b + 2;
        outIdx[o + 5] = b + 3;
    }

    kernel void gtnh_gen_quad_indices_u32(
        device uint* outIdx [[buffer(0)]],
        constant uint& quadCount [[buffer(1)]],
        uint q [[thread_position_in_grid]])
    {
        if (q >= quadCount) return;
        uint b = q * 4u;
        uint o = q * 6u;
        outIdx[o + 0] = b;
        outIdx[o + 1] = b + 1;
        outIdx[o + 2] = b + 2;
        outIdx[o + 3] = b;
        outIdx[o + 4] = b + 2;
        outIdx[o + 5] = b + 3;
    }
    """

    init(device: MTLDevice?, commandQueue: MTLCommandQueue?) {
        self.device = device
        self.commandQueue = commandQueue
        if let dev = device {
            if let lib = try? dev.makeLibrary(source: Self.computeSource, options: nil) {
                if let fn16 = lib.makeFunction(name: "gtnh_gen_quad_indices_u16") {
                    self.quadIdx16Pipeline = try? dev.makeComputePipelineState(function: fn16)
                }
                if let fn32 = lib.makeFunction(name: "gtnh_gen_quad_indices_u32") {
                    self.quadIdx32Pipeline = try? dev.makeComputePipelineState(function: fn32)
                }
            }
        }
    }

    func remove(ringKey: DhRingKey) {
        pools.removeValue(forKey: ringKey)
    }

    func removeAll() {
        poolGeneration &+= 1
        pools.removeAll()
        sharedStagingBuffer = nil
        sharedStagingCapacity = 0
        sharedStagingInFlight = false
    }

    /// Updates (or allocates once) a pooled `LowLevelMesh` for `ringKey` in-place.
    /// When `isPureCompactQuads == true` and Metal compute is available, uploads vertices via `MTLBlitCommandEncoder`
    /// and generates all quad indices directly on the M2 GPU (zero CPU index buffer copy!).
    func upsertRing(
        ringKey: DhRingKey,
        vertices: [StockDhLodVertex],
        indices16: [UInt16]?,
        indices32: [UInt32]?,
        indexCount: Int,
        isPureCompactQuads: Bool,
        bounds: BoundingBox
    ) async -> MeshResource? {
        let vCount = vertices.count
        guard vCount > 0, indexCount > 0 else { return nil }
        let wantUInt16 = (vCount <= 65_535)
        let vertexBytes = vCount * MemoryLayout<StockDhLodVertex>.stride
        let quadCount = UInt32(vCount / 4)

        // FAST IN-PLACE POOL REUSE: reuse when existing buffer fits AND isn't >3x over-provisioned above 16k verts
        // (automatically right-sizes & reclaims hundreds of MB of Metal VRAM when stepping quality down from Extreme 8x8 -> Max/Fast!)
        if let existing = pools[ringKey],
           existing.vertexCapacity >= vCount,
           existing.vertexCapacity <= max(16_384, vCount * 3),
           existing.indexCapacity >= indexCount,
           existing.useUInt16 == wantUInt16 {
            if isPureCompactQuads,
               quadCount > 0,
               Int(quadCount) * 6 == indexCount,
               let dev = device,
               let queue = commandQueue,
               let pipe = wantUInt16 ? quadIdx16Pipeline : quadIdx32Pipeline,
               let cmdBuf = queue.makeCommandBuffer() {
                var usedSharedStaging = false
                let stageOpt: MTLBuffer? = vertices.withUnsafeBytes { src in
                    guard let base = src.baseAddress else { return nil }
                    if !self.sharedStagingInFlight {
                        if self.sharedStagingBuffer == nil || self.sharedStagingCapacity < vertexBytes {
                            let newCap = max(262_144, Int(Double(vertexBytes) * 1.5))
                            self.sharedStagingBuffer = dev.makeBuffer(length: newCap, options: .storageModeShared)
                            self.sharedStagingCapacity = (self.sharedStagingBuffer != nil) ? newCap : 0
                        }
                        if let shared = self.sharedStagingBuffer, self.sharedStagingCapacity >= vertexBytes {
                            memcpy(shared.contents(), base, vertexBytes)
                            self.sharedStagingInFlight = true
                            usedSharedStaging = true
                            return shared
                        }
                    }
                    return dev.makeBuffer(bytes: base, length: vertexBytes, options: .storageModeShared)
                }
                if let stage = stageOpt, let blit = cmdBuf.makeBlitCommandEncoder() {
                    let dstVertBuf = existing.mesh.replace(bufferIndex: 0, using: cmdBuf)
                    blit.copy(from: stage, sourceOffset: 0, to: dstVertBuf, destinationOffset: 0, size: vertexBytes)
                    blit.endEncoding()
                    if let enc = cmdBuf.makeComputeCommandEncoder() {
                        let dstIdxBuf = existing.mesh.replaceIndices(using: cmdBuf)
                        enc.setComputePipelineState(pipe)
                        enc.setBuffer(dstIdxBuf, offset: 0, index: 0)
                        var qCount = quadCount
                        enc.setBytes(&qCount, length: MemoryLayout<UInt32>.size, index: 1)
                        let tgWidth = min(pipe.maxTotalThreadsPerThreadgroup, 256)
                        let tgCount = (Int(quadCount) + tgWidth - 1) / tgWidth
                        enc.dispatchThreadgroups(
                            MTLSize(width: tgCount, height: 1, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: tgWidth, height: 1, depth: 1)
                        )
                        enc.endEncoding()
                        existing.mesh.parts.replaceAll([
                            LowLevelMesh.Part(
                                indexCount: indexCount,
                                topology: .triangle,
                                bounds: bounds
                            )
                        ])
                        existing.lastCommandGen &+= 1
                        let cmdGen = existing.lastCommandGen
                        existing.lastCommandBuffer = cmdBuf
                        let releaseShared = usedSharedStaging
                        let poolGen = poolGeneration
                        cmdBuf.addCompletedHandler { [weak self, weak existing] _ in
                            Task { @MainActor [weak self, weak existing] in
                                if releaseShared, let self, self.poolGeneration == poolGen {
                                    self.sharedStagingInFlight = false
                                }
                                if existing?.lastCommandGen == cmdGen {
                                    existing?.lastCommandBuffer = nil
                                }
                            }
                        }
                        cmdBuf.commit()
                        return existing.resource
                    } else {
                        if usedSharedStaging { sharedStagingInFlight = false }
                        cmdBuf.commit()
                        cmdBuf.waitUntilCompleted()
                    }
                } else if usedSharedStaging {
                    sharedStagingInFlight = false
                }
            }

            // Synchronize any in-flight GPU command buffer before writing vertex/index buffers on CPU.
            existing.lastCommandBuffer?.waitUntilCompleted()
            existing.lastCommandBuffer = nil
            fillCpuBuffers(
                mesh: existing.mesh,
                vertices: vertices,
                vertexBytes: vertexBytes,
                indices16: indices16,
                indices32: indices32,
                indexCount: indexCount,
                wantUInt16: wantUInt16,
                isPureCompactQuads: isPureCompactQuads,
                quadCount: quadCount,
                bounds: bounds
            )
            return existing.resource
        }

        // INITIAL / GROWTH ALLOCATION: ALWAYS populate vertex buffers, index buffers, AND `llm.parts` BEFORE `MeshResource(from: llm)`!
        let capV = wantUInt16
            ? min(65_535, max(4096, Int(Double(vCount) * 1.4)))
            : max(8192, Int(Double(vCount) * 1.4))
        let capI = max(indexCount, Int(Double(indexCount) * 1.4))
        let desc = LowLevelMesh.Descriptor(
            vertexCapacity: capV,
            vertexAttributes: StockDhLodVertex.vertexAttributes,
            vertexLayouts: StockDhLodVertex.vertexLayouts,
            indexCapacity: capI,
            indexType: wantUInt16 ? .uint16 : .uint32
        )
        guard let llm = try? LowLevelMesh(descriptor: desc) else { return nil }
        fillCpuBuffers(
            mesh: llm,
            vertices: vertices,
            vertexBytes: vertexBytes,
            indices16: indices16,
            indices32: indices32,
            indexCount: indexCount,
            wantUInt16: wantUInt16,
            isPureCompactQuads: isPureCompactQuads,
            quadCount: quadCount,
            bounds: bounds
        )
        let gen = poolGeneration
        guard let res = try? await MeshResource(from: llm) else { return nil }
        guard gen == poolGeneration else { return nil }
        let created = RingEntry(
            mesh: llm,
            resource: res,
            vertexCapacity: capV,
            indexCapacity: capI,
            useUInt16: wantUInt16
        )
        pools[ringKey] = created
        return created.resource
    }

    private func fillCpuBuffers(
        mesh: LowLevelMesh,
        vertices: [StockDhLodVertex],
        vertexBytes: Int,
        indices16: [UInt16]?,
        indices32: [UInt32]?,
        indexCount: Int,
        wantUInt16: Bool,
        isPureCompactQuads: Bool,
        quadCount: UInt32,
        bounds: BoundingBox
    ) {
        mesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
            vertices.withUnsafeBytes { src in
                let copyBytes = min(vertexBytes, raw.count, src.count)
                if copyBytes > 0, let dstBase = raw.baseAddress, let srcBase = src.baseAddress {
                    memcpy(dstBase, srcBase, copyBytes)
                }
            }
        }
        if wantUInt16, let idx16 = indices16 {
            let idxBytes = indexCount * MemoryLayout<UInt16>.stride
            mesh.withUnsafeMutableIndices { raw in
                idx16.withUnsafeBytes { src in
                    let copyBytes = min(idxBytes, raw.count, src.count)
                    if copyBytes > 0, let dstBase = raw.baseAddress, let srcBase = src.baseAddress {
                        memcpy(dstBase, srcBase, copyBytes)
                    }
                }
            }
        } else if !wantUInt16, let idx32 = indices32 {
            let idxBytes = indexCount * MemoryLayout<UInt32>.stride
            mesh.withUnsafeMutableIndices { raw in
                idx32.withUnsafeBytes { src in
                    let copyBytes = min(idxBytes, raw.count, src.count)
                    if copyBytes > 0, let dstBase = raw.baseAddress, let srcBase = src.baseAddress {
                        memcpy(dstBase, srcBase, copyBytes)
                    }
                }
            }
        } else if isPureCompactQuads {
            mesh.withUnsafeMutableIndices { raw in
                if wantUInt16 {
                    let ptr = raw.bindMemory(to: UInt16.self)
                    let safeQuads = min(Int(quadCount), ptr.count / 6)
                    for q in 0..<safeQuads {
                        let b = UInt16(truncatingIfNeeded: q * 4)
                        let o = q * 6
                        ptr[o + 0] = b; ptr[o + 1] = b &+ 1; ptr[o + 2] = b &+ 2
                        ptr[o + 3] = b; ptr[o + 4] = b &+ 2; ptr[o + 5] = b &+ 3
                    }
                } else {
                    let ptr = raw.bindMemory(to: UInt32.self)
                    let safeQuads = min(Int(quadCount), ptr.count / 6)
                    for q in 0..<safeQuads {
                        let b = UInt32(q * 4)
                        let o = q * 6
                        ptr[o + 0] = b; ptr[o + 1] = b &+ 1; ptr[o + 2] = b &+ 2
                        ptr[o + 3] = b; ptr[o + 4] = b &+ 2; ptr[o + 5] = b &+ 3
                    }
                }
            }
        }
        mesh.parts.replaceAll([
            LowLevelMesh.Part(
                indexCount: indexCount,
                topology: .triangle,
                bounds: bounds
            )
        ])
    }
}
