import Foundation
import RealityKit
import Metal
import UIKit
import simd

@MainActor
final class SceneManager: ObservableObject {
    let worldRoot = Entity()
    let dioramaContainer = Entity()
    let immersiveContainer = Entity()

    @Published var activeEntitiesCount: Int = 0
    @Published var activeTriangles: Int = 0
    @Published var dioramaScale: Float = 0.0068
    @Published var dioramaOffset: SIMD3<Float> = SIMD3<Float>(0, -0.06, 0)
    @Published var yawRadians: Float = 0.0
    @Published var isTabletopOpen: Bool = false
    @Published var isControlPanelOpen: Bool = false
    @Published var isInspectorWindowOpen: Bool = false
    @Published var isImmersiveOpen: Bool = false
    @Published var showPerfHud: Bool = true
    @Published var showAlertBeacons: Bool = true {
        didSet {
            alertBeaconsRoot.isEnabled = showAlertBeacons
        }
    }
    @Published var alertBeacons: [AlertBeacon] = []
    @Published var inspectedBlock: InspectResult? = nil
    @Published var tabletopShadowsEnabled: Bool = true
    @Published var immersiveShadowsEnabled: Bool = false
    @Published var immersiveFlyOffset: SIMD3<Float> = SIMD3<Float>(0, -1.6, -4.0)
    @Published var immersiveYawRadians: Float = 0.0
    @Published var timeOfDay: TimeOfDay = .day {
        didSet {
            if oldValue != timeOfDay {
                applyTimeOfDayLighting()
            }
        }
    }
    var pendingMeshCount: Int { pendingByKey.count }

    @Published var xrayFilter: XRayFilter = .off {
        didSet {
            if oldValue != xrayFilter {
                applyXRayMaterials()
            }
        }
    }
    @Published var maxSubchunkY: Int = 15 {
        didSet {
            if oldValue != maxSubchunkY {
                applyYCutaway()
            }
        }
    }

    private var entities: [SubchunkKey: ModelEntity] = [:]
    private var entityColorBuckets: [SubchunkKey: [UInt32]] = [:]
    private var tintedMaterialCache: [String: RealityKit.Material] = [:]
    private var triangleCounts: [SubchunkKey: Int] = [:]
    private var runningTriangleTotal: Int = 0
    private var pendingByKey: [SubchunkKey: NearSubchunkPacket] = [:]
    private var pendingOrder: [SubchunkKey] = []
    private var collisionTasks: [SubchunkKey: Task<Void, Never>] = [:]
    private var drainTimer: Timer?
    private var atlasTexture: TextureResource?
    private var liveLowLevelAtlas: LowLevelTexture?
    private var atlasStagingTexture: MTLTexture?
    private var atlasWidthPx: Int = 0
    private var atlasHeightPx: Int = 0
    private let mtlDevice: MTLDevice? = MTLCreateSystemDefaultDevice()
    private lazy var mtlCommandQueue: MTLCommandQueue? = mtlDevice?.makeCommandQueue()
    private var voxelOpaqueShaderTemplate: ShaderGraphMaterial?
    private var voxelTranslucentShaderTemplate: ShaderGraphMaterial?
    private var playerBeaconEntity: ModelEntity?
    private var selectionHighlightEntity: ModelEntity?
    private var lastPlayerWorldPos: SIMD3<Float> = .zero
    private let alertBeaconsRoot = Entity()
    private var alertBeaconEntities: [String: Entity] = [:]
    private let faultBeamMesh = MeshResource.generateBox(size: SIMD3<Float>(0.24, 6.0, 0.24), cornerRadius: 0.08)
    private let faultDiamondMesh = MeshResource.generateBox(size: SIMD3<Float>(0.78, 0.78, 0.78), cornerRadius: 0.12)
    private let faultMaterial = UnlitMaterial(color: UIColor(red: 1.0, green: 0.22, blue: 0.18, alpha: 0.92))
    private let maintenanceMaterial = UnlitMaterial(color: UIColor(red: 1.0, green: 0.65, blue: 0.08, alpha: 0.92))

    // Shared materials (reused across all subchunks for 90 fps performance)
    private var opaqueMaterial = PhysicallyBasedMaterial()
    private var opaqueShadedMaterial = PhysicallyBasedMaterial()
    private var opaqueTorchlitMaterial = PhysicallyBasedMaterial()
    private var opaqueDarkMaterial = PhysicallyBasedMaterial()
    private var emissiveMaterial = PhysicallyBasedMaterial()
    private var translucentMaterial = PhysicallyBasedMaterial()
    private var xrayDimmedMaterial = PhysicallyBasedMaterial()
    private var infraHighlightMaterial = UnlitMaterial(color: .white)

    private var worldOrigin: SIMD3<Float> = .zero

    init() {
        worldRoot.name = "GTNHWorldRoot"
        worldRoot.components.set(GroundingShadowComponent(castsShadow: true))
        dioramaContainer.name = "DioramaContainer"
        immersiveContainer.name = "FullScaleContainer"
        dioramaContainer.addChild(worldRoot)

        // Glowing cyan live player beacon
        let beaconMesh = MeshResource.generateBox(size: SIMD3<Float>(0.55, 1.75, 0.55), cornerRadius: 0.25)
        let beaconMat = UnlitMaterial(color: UIColor(red: 0.0, green: 0.90, blue: 1.0, alpha: 0.85))
        let beacon = ModelEntity(mesh: beaconMesh, materials: [beaconMat])
        beacon.name = "PlayerBeacon"
        beacon.isEnabled = false
        worldRoot.addChild(beacon)
        playerBeaconEntity = beacon

        alertBeaconsRoot.name = "AlertBeaconsRoot"
        worldRoot.addChild(alertBeaconsRoot)

        // Glowing cyan 3D selection highlight cube for VR Tap-to-Inspect feedback
        let selMesh = MeshResource.generateBox(size: SIMD3<Float>(1.06, 1.06, 1.06), cornerRadius: 0.04)
        var selMat = UnlitMaterial(color: UIColor(red: 0.0, green: 0.88, blue: 1.0, alpha: 1.0))
        selMat.blending = .transparent(opacity: .init(scale: 0.32))
        let sel = ModelEntity(mesh: selMesh, materials: [selMat])
        sel.name = "SelectionHighlight"
        sel.isEnabled = false
        worldRoot.addChild(sel)
        selectionHighlightEntity = sel

        configureBaseMaterials()
        applyTimeOfDayLighting()
        loadNearestShaderTemplates()

        // Drain up to 6 subchunk mesh uploads per tick (~60Hz) to avoid 90fps frame spikes
        drainTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.flushPendingMeshes(limit: 6)
            }
        }
    }

    private func configureBaseMaterials() {
        // Alpha cutout (opacityThreshold = 0.5) eliminates black outlines around transparent pixels
        // on torches, leaves, glass frames, crop sticks, and modded TileEntities!
        opaqueMaterial.roughness = .init(floatLiteral: 0.90)
        opaqueMaterial.metallic = .init(floatLiteral: 0.0)
        opaqueMaterial.opacityThreshold = 0.5
        opaqueMaterial.faceCulling = .back

        opaqueShadedMaterial.roughness = .init(floatLiteral: 0.94)
        opaqueShadedMaterial.metallic = .init(floatLiteral: 0.0)
        opaqueShadedMaterial.opacityThreshold = 0.5
        opaqueShadedMaterial.faceCulling = .back

        opaqueTorchlitMaterial.roughness = .init(floatLiteral: 0.88)
        opaqueTorchlitMaterial.metallic = .init(floatLiteral: 0.0)
        opaqueTorchlitMaterial.opacityThreshold = 0.5
        opaqueTorchlitMaterial.faceCulling = .back

        opaqueDarkMaterial.roughness = .init(floatLiteral: 0.96)
        opaqueDarkMaterial.metallic = .init(floatLiteral: 0.0)
        opaqueDarkMaterial.opacityThreshold = 0.5
        opaqueDarkMaterial.faceCulling = .back

        emissiveMaterial.roughness = .init(floatLiteral: 1.0)
        emissiveMaterial.metallic = .init(floatLiteral: 0.0)
        emissiveMaterial.opacityThreshold = 0.5
        emissiveMaterial.emissiveIntensity = 0.18
        emissiveMaterial.faceCulling = .none

        translucentMaterial.roughness = .init(floatLiteral: 0.22)
        translucentMaterial.metallic = .init(floatLiteral: 0.0)
        translucentMaterial.blending = .transparent(opacity: .init(scale: 0.58))
        translucentMaterial.faceCulling = .none

        xrayDimmedMaterial.roughness = .init(floatLiteral: 0.95)
        xrayDimmedMaterial.metallic = .init(floatLiteral: 0.0)
        xrayDimmedMaterial.blending = .transparent(opacity: .init(scale: 0.12))
    }

    func resetDioramaView() {
        dioramaScale = 0.0068
        dioramaOffset = SIMD3<Float>(0, -0.06, 0)
        yawRadians = 0.0
    }

    func moveImmersive(dx: Float, dy: Float, dz: Float) {
        immersiveFlyOffset += SIMD3<Float>(dx, dy, dz)
    }

    func snapImmersiveToPlayer() {
        let local = lastPlayerWorldPos - worldOrigin
        immersiveYawRadians = 0.0
        immersiveFlyOffset = SIMD3<Float>(-local.x, -local.y - 1.6, -local.z - 2.5)
    }

    func flyImmersiveTo(x: Int, y: Int, z: Int) {
        let local = SIMD3<Float>(Float(x), Float(y), Float(z)) - worldOrigin
        immersiveYawRadians = 0.0
        immersiveFlyOffset = SIMD3<Float>(-local.x - 0.5, -local.y - 1.6, -local.z - 3.0)
    }

    func worldCoordinates(forWorldRootLocalPoint localPoint: SIMD3<Float>) -> SIMD3<Float> {
        localPoint + worldOrigin
    }

    func localPositionInWorldRoot(x: Int, y: Int, z: Int) -> SIMD3<Float> {
        SIMD3<Float>(
            Float(x) + 0.5 - worldOrigin.x,
            Float(y) + 0.5 - worldOrigin.y,
            Float(z) + 0.5 - worldOrigin.z
        )
    }

    func setInspectedBlock(_ result: InspectResult?) {
        inspectedBlock = result
        guard let sel = selectionHighlightEntity else { return }
        if let r = result {
            sel.position = localPositionInWorldRoot(x: r.x, y: r.y, z: r.z)
            sel.isEnabled = true
        } else {
            sel.isEnabled = false
        }
    }

    func updateAlertBeacons(_ alerts: [AlertBeacon]) {
        if alertBeacons != alerts {
            alertBeacons = alerts
        }
        let activeIds = Set(alerts.map { $0.id })
        for (id, entity) in alertBeaconEntities where !activeIds.contains(id) {
            entity.removeFromParent()
            alertBeaconEntities.removeValue(forKey: id)
        }
        for alert in alerts {
            let pos = SIMD3<Float>(
                Float(alert.x) + 0.5 - worldOrigin.x,
                Float(alert.y) + 1.0 - worldOrigin.y,
                Float(alert.z) + 0.5 - worldOrigin.z
            )
            if let existing = alertBeaconEntities[alert.id] {
                existing.position = pos
            } else {
                let mat = alert.severity == "fault" ? faultMaterial : maintenanceMaterial
                let group = Entity()
                group.name = "Alert_\(alert.id)"
                group.position = pos

                let beam = ModelEntity(mesh: faultBeamMesh, materials: [mat])
                beam.position = SIMD3<Float>(0, 3.0, 0)
                group.addChild(beam)

                let diamond = ModelEntity(mesh: faultDiamondMesh, materials: [mat])
                diamond.position = SIMD3<Float>(0, 6.6, 0)
                let q1 = simd_quatf(angle: .pi / 4, axis: SIMD3<Float>(1, 0, 0))
                let q2 = simd_quatf(angle: .pi / 4, axis: SIMD3<Float>(0, 0, 1))
                diamond.orientation = q1 * q2
                group.addChild(diamond)

                alertBeaconsRoot.addChild(group)
                alertBeaconEntities[alert.id] = group
            }
        }
    }

    func updatePlayerBeacon(x: Float, y: Float, z: Float, yawDeg: Float) {
        lastPlayerWorldPos = SIMD3<Float>(x, y, z)
        guard let beacon = playerBeaconEntity else { return }
        beacon.position = SIMD3<Float>(x - worldOrigin.x, y - worldOrigin.y + 0.9, z - worldOrigin.z)
        beacon.orientation = simd_quatf(angle: -yawDeg * .pi / 180.0, axis: SIMD3<Float>(0, 1, 0))
        beacon.isEnabled = true
    }

    func unloadSubchunk(dim: Int32, cx: Int32, cy: Int32, cz: Int32) {
        var removed = false
        for layer in RenderLayer.allCases {
            let key = SubchunkKey(dim: dim, cx: cx, cy: cy, cz: cz, layer: layer)
            collisionTasks.removeValue(forKey: key)?.cancel()
            pendingByKey.removeValue(forKey: key)
            if let existing = entities.removeValue(forKey: key) {
                existing.removeFromParent()
                entityColorBuckets.removeValue(forKey: key)
                if let oldTris = triangleCounts.removeValue(forKey: key) {
                    runningTriangleTotal = max(0, runningTriangleTotal - oldTris)
                }
                removed = true
            }
        }
        if removed {
            activeEntitiesCount = entities.count
            activeTriangles = runningTriangleTotal
        }
    }

    func attachToDiorama() {
        if worldRoot.parent !== dioramaContainer {
            dioramaContainer.addChild(worldRoot)
        }
    }

    func attachToImmersive() {
        if worldRoot.parent !== immersiveContainer {
            immersiveContainer.addChild(worldRoot)
        }
    }

    func setWorldOrigin(_ origin: SIMD3<Float>) {
        if simd_distance(worldOrigin, origin) > 0.01 {
            worldOrigin = origin
            for (key, entity) in entities {
                entity.position = subchunkPosition(for: key)
            }
            for alert in alertBeacons {
                if let entity = alertBeaconEntities[alert.id] {
                    entity.position = SIMD3<Float>(
                        Float(alert.x) + 0.5 - worldOrigin.x,
                        Float(alert.y) + 1.0 - worldOrigin.y,
                        Float(alert.z) + 0.5 - worldOrigin.z
                    )
                }
            }
            if let r = inspectedBlock, let sel = selectionHighlightEntity {
                sel.position = localPositionInWorldRoot(x: r.x, y: r.y, z: r.z)
            }
        }
    }

    private func loadNearestShaderTemplates() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let opaque = try? await ShaderGraphMaterial(
                named: "/Root/VoxelOpaque",
                from: "VoxelMaterials.usda",
                in: .main
            )
            let translucent = try? await ShaderGraphMaterial(
                named: "/Root/VoxelTranslucent",
                from: "VoxelMaterials.usda",
                in: .main
            )
            if opaque != nil || translucent != nil {
                self.voxelOpaqueShaderTemplate = opaque
                self.voxelTranslucentShaderTemplate = translucent
                self.tintedMaterialCache.removeAll()
                self.applyXRayMaterials()
            }
        }
    }

    func installAtlas(pngData: Data) {
        guard let uiImage = UIImage(data: pngData),
              let cgImage = uiImage.cgImage else {
            return
        }
        installAtlas(cgImage: cgImage)
    }

    func installAtlas(cgImage: CGImage) {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return }

        // Prefer a GPU-patchable visionOS 2.0 LowLevelTexture (mipmapLevelCount = 1) so 0x0C live animations
        // & newly discovered active-atlas tiles update in ~0.16ms with zero material/mesh rebuilds!
        // Note: LowLevelTexture uses Metal's top-left origin without TextureResource(image:)'s implicit V-flip,
        // so we flip rows vertically (`flipY: true`) to match standard OpenGL/RealityKit bottom-left UVs!
        if let device = mtlDevice, let queue = mtlCommandQueue,
           let rgba = rasterizeRGBA8(cgImage: cgImage, width: w, height: h, flipY: true) {
            var llDesc = LowLevelTexture.Descriptor()
            llDesc.textureType = .type2D
            llDesc.pixelFormat = .rgba8Unorm_srgb
            llDesc.width = w
            llDesc.height = h
            llDesc.mipmapLevelCount = 1
            llDesc.textureUsage = [.shaderRead]

            let stDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm_srgb,
                width: w,
                height: h,
                mipmapped: false
            )
            stDesc.storageMode = .shared
            stDesc.usage = [.shaderRead]

            if let llTex = try? LowLevelTexture(descriptor: llDesc),
               let staging = device.makeTexture(descriptor: stDesc),
               let texRes = try? TextureResource(from: llTex) {
                rgba.withUnsafeBytes { ptr in
                    guard let base = ptr.baseAddress else { return }
                    staging.replace(
                        region: MTLRegionMake2D(0, 0, w, h),
                        mipmapLevel: 0,
                        withBytes: base,
                        bytesPerRow: w * 4
                    )
                }
                if let cmdBuf = queue.makeCommandBuffer(),
                   let blit = cmdBuf.makeBlitCommandEncoder() {
                    let dst = llTex.replace(using: cmdBuf)
                    blit.copy(from: staging, to: dst)
                    blit.endEncoding()
                    cmdBuf.commit()
                }
                liveLowLevelAtlas = llTex
                atlasStagingTexture = staging
                atlasWidthPx = w
                atlasHeightPx = h
                atlasTexture = texRes
                applyTimeOfDayLighting()
                return
            }
        }

        // Fallback: mipmapsMode = .none prevents neighbor tile bleeding on standard TextureResource
        let opts = TextureResource.CreateOptions(semantic: .color, mipmapsMode: .none)
        guard let texture = try? TextureResource(image: cgImage, options: opts) else {
            return
        }
        liveLowLevelAtlas = nil
        atlasStagingTexture = nil
        atlasWidthPx = w
        atlasHeightPx = h
        atlasTexture = texture
        applyTimeOfDayLighting()
    }

    /// Blits incremental active-atlas & live-animation tile patches (`0x0C ATLAS_TILE_PATCH`)
    /// directly onto the GPU texture via a single triple-buffer-safe Metal blit (~0.16ms on M2).
    func applyAtlasTilePatches(_ patches: [(Int, Int, Int, Int, CGImage)]) {
        guard !patches.isEmpty,
              let llTex = liveLowLevelAtlas,
              let staging = atlasStagingTexture,
              let queue = mtlCommandQueue else {
            return
        }
        var dirty = false
        for (dx, dy, w, h, cg) in patches {
            guard dx >= 0, dy >= 0, w > 0, h > 0,
                  dx + w <= atlasWidthPx, dy + h <= atlasHeightPx,
                  let rgba = rasterizeRGBA8(cgImage: cg, width: w, height: h, flipY: true) else {
                continue
            }
            // Flip destination Y into LowLevelTexture's flipped row layout (top-down dy -> bottom-up mtlY)
            let mtlY = atlasHeightPx - dy - h
            rgba.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                staging.replace(
                    region: MTLRegionMake2D(dx, mtlY, w, h),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: w * 4
                )
            }
            dirty = true
        }
        guard dirty,
              let cmdBuf = queue.makeCommandBuffer(),
              let blit = cmdBuf.makeBlitCommandEncoder() else {
            return
        }
        let dst = llTex.replace(using: cmdBuf)
        blit.copy(from: staging, to: dst)
        blit.endEncoding()
        cmdBuf.commit()
    }

    private func rasterizeRGBA8(cgImage: CGImage, width: Int, height: Int, flipY: Bool) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let ok = bytes.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width * 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .none
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
            if flipY {
                ctx.translateBy(x: 0, y: CGFloat(height))
                ctx.scaleBy(x: 1, y: -1)
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? bytes : nil
    }

    func enqueueSubchunk(_ packet: NearSubchunkPacket) {
        let key = packet.key
        if pendingByKey[key] == nil {
            pendingOrder.append(key)
        }
        // Coalesce rapid updates for the same subchunk so only the newest geometry is built
        pendingByKey[key] = packet
    }

    func clearWorld() {
        for (_, task) in collisionTasks { task.cancel() }
        collisionTasks.removeAll()
        pendingByKey.removeAll()
        pendingOrder.removeAll()
        for (_, entity) in entities {
            entity.removeFromParent()
        }
        entities.removeAll()
        entityColorBuckets.removeAll()
        triangleCounts.removeAll()
        runningTriangleTotal = 0
        activeEntitiesCount = 0
        activeTriangles = 0
    }

    private func applyTimeOfDayLighting() {
        let texParam: MaterialParameters.Texture? = atlasTexture.map { .init($0) }

        let (dayTint, shadeTint, torchTint, torchEmissive, darkTint): (UIColor, UIColor, UIColor, Float, UIColor) = {
            switch timeOfDay {
            case .day:
                return (
                    UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
                    UIColor(red: 0.68, green: 0.70, blue: 0.76, alpha: 1.0),
                    UIColor(red: 1.0, green: 0.90, blue: 0.74, alpha: 1.0),
                    0.22,
                    UIColor(red: 0.34, green: 0.36, blue: 0.42, alpha: 1.0)
                )
            case .sunset:
                return (
                    UIColor(red: 1.0, green: 0.84, blue: 0.68, alpha: 1.0),
                    UIColor(red: 0.58, green: 0.50, blue: 0.58, alpha: 1.0),
                    UIColor(red: 1.0, green: 0.86, blue: 0.64, alpha: 1.0),
                    0.34,
                    UIColor(red: 0.26, green: 0.24, blue: 0.34, alpha: 1.0)
                )
            case .night:
                return (
                    UIColor(red: 0.36, green: 0.42, blue: 0.60, alpha: 1.0),
                    UIColor(red: 0.22, green: 0.26, blue: 0.40, alpha: 1.0),
                    UIColor(red: 1.0, green: 0.84, blue: 0.58, alpha: 1.0),
                    0.48,
                    UIColor(red: 0.14, green: 0.16, blue: 0.24, alpha: 1.0)
                )
            }
        }()

        opaqueMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: dayTint, texture: texParam)
        opaqueShadedMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: shadeTint, texture: texParam)
        opaqueTorchlitMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: torchTint, texture: texParam)
        opaqueTorchlitMaterial.emissiveColor = PhysicallyBasedMaterial.EmissiveColor(
            color: UIColor(red: 1.0, green: 0.78, blue: 0.44, alpha: 1.0),
            texture: texParam
        )
        opaqueTorchlitMaterial.emissiveIntensity = torchEmissive

        opaqueDarkMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: darkTint, texture: texParam)
        emissiveMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: .white, texture: texParam)
        emissiveMaterial.emissiveColor = PhysicallyBasedMaterial.EmissiveColor(
            color: UIColor(red: 1.0, green: 0.90, blue: 0.72, alpha: 1.0),
            texture: texParam
        )
        translucentMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: dayTint, texture: texParam)
        xrayDimmedMaterial.baseColor = PhysicallyBasedMaterial.BaseColor(tint: .white, texture: texParam)

        if let texParam {
            infraHighlightMaterial.color = .init(tint: .white, texture: texParam)
        }

        tintedMaterialCache.removeAll()
        applyXRayMaterials()
    }

    private func flushPendingMeshes(limit: Int) {
        guard !pendingOrder.isEmpty else { return }
        var processed = 0
        var changed = false
        while processed < limit && !pendingOrder.isEmpty {
            let key = pendingOrder.removeFirst()
            guard let packet = pendingByKey.removeValue(forKey: key) else { continue }
            applySubchunkPacket(packet)
            processed += 1
            changed = true
        }
        if changed {
            activeEntitiesCount = entities.count
            activeTriangles = runningTriangleTotal
        }
    }

    private func applySubchunkPacket(_ packet: NearSubchunkPacket) {
        let key = packet.key
        collisionTasks.removeValue(forKey: key)?.cancel()

        if packet.indices.isEmpty {
            if let existing = entities.removeValue(forKey: key) {
                existing.removeFromParent()
            }
            entityColorBuckets.removeValue(forKey: key)
            if let oldTris = triangleCounts.removeValue(forKey: key) {
                runningTriangleTotal = max(0, runningTriangleTotal - oldTris)
            }
            return
        }

        // Partition triangles by quantized Vertex36 RGB color so GregTech pipes, cables, wires, ores & grass
        // render with their exact real textures + material colors in RealityKit!
        var bucketIndices: [UInt32: [UInt32]] = [:]
        var bucketOrder: [UInt32] = []
        let triCount = packet.indices.count / 3
        let hasColors = packet.colors.count == packet.positions.count
        for t in 0..<triCount {
            let i0 = packet.indices[t * 3]
            let i1 = packet.indices[t * 3 + 1]
            let i2 = packet.indices[t * 3 + 2]
            let rgb: UInt32 = hasColors && Int(i0) < packet.colors.count ? packet.colors[Int(i0)] : 0xFFFFFF
            if bucketIndices[rgb] == nil {
                bucketOrder.append(rgb)
                bucketIndices[rgb] = []
            }
            bucketIndices[rgb]!.append(i0)
            bucketIndices[rgb]!.append(i1)
            bucketIndices[rgb]!.append(i2)
        }

        var descriptors: [MeshDescriptor] = []
        var mats: [RealityKit.Material] = []
        descriptors.reserveCapacity(bucketOrder.count)
        mats.reserveCapacity(bucketOrder.count)

        if bucketOrder.count == 1, let rgb = bucketOrder.first {
            // Fast path: single-color subchunk uses packet buffers directly with zero copying
            var desc = MeshDescriptor(name: "sc_\(key.cx)_\(key.cy)_\(key.cz)_\(key.layer.rawValue)_0")
            desc.positions = MeshBuffer(packet.positions)
            desc.normals = MeshBuffer(packet.normals)
            desc.textureCoordinates = MeshBuffer(packet.uvs)
            desc.primitives = .triangles(packet.indices)
            descriptors.append(desc)
            mats.append(material(for: key.layer, rgb: rgb))
        } else {
            // Multi-color path: compact ONLY referenced vertices per bucket so GPU VRAM & collision meshes
            // never duplicate the entire subchunk's vertex arrays N times!
            let totalVerts = packet.positions.count
            var remap = [Int32](repeating: -1, count: totalVerts)
            var usedOriginal: [Int] = []
            usedOriginal.reserveCapacity(256)

            for (idx, rgb) in bucketOrder.enumerated() {
                guard let rawIdxs = bucketIndices[rgb], !rawIdxs.isEmpty else { continue }
                var bPos: [SIMD3<Float>] = []
                var bNorm: [SIMD3<Float>] = []
                var bUv: [SIMD2<Float>] = []
                var bIdx: [UInt32] = []
                bIdx.reserveCapacity(rawIdxs.count)

                for origIdx32 in rawIdxs {
                    let orig = Int(origIdx32)
                    var mapped = remap[orig]
                    if mapped < 0 {
                        mapped = Int32(bPos.count)
                        remap[orig] = mapped
                        usedOriginal.append(orig)
                        bPos.append(packet.positions[orig])
                        bNorm.append(packet.normals[orig])
                        bUv.append(packet.uvs[orig])
                    }
                    bIdx.append(UInt32(mapped))
                }
                // Reset only touched entries in O(bucketVerts)
                for orig in usedOriginal { remap[orig] = -1 }
                usedOriginal.removeAll(keepingCapacity: true)

                var desc = MeshDescriptor(name: "sc_\(key.cx)_\(key.cy)_\(key.cz)_\(key.layer.rawValue)_\(idx)")
                desc.positions = MeshBuffer(bPos)
                desc.normals = MeshBuffer(bNorm)
                desc.textureCoordinates = MeshBuffer(bUv)
                desc.primitives = .triangles(bIdx)
                descriptors.append(desc)
                mats.append(material(for: key.layer, rgb: rgb))
            }
        }

        guard !descriptors.isEmpty, let mesh = try? MeshResource.generate(from: descriptors) else {
            return
        }

        entityColorBuckets[key] = bucketOrder
        let targetEntity: ModelEntity
        if let existing = entities[key] {
            existing.model?.mesh = mesh
            existing.model?.materials = mats
            targetEntity = existing
        } else {
            let entity = ModelEntity(mesh: mesh, materials: mats)
            entity.position = subchunkPosition(for: key)
            entity.isEnabled = Int(key.cy) <= maxSubchunkY
            entity.components.set(InputTargetComponent())
            worldRoot.addChild(entity)
            entities[key] = entity
            targetEntity = entity
        }
        // Generate exact static mesh collision off the main thread; cancelled automatically if superseded or unloaded
        let meshForCollision = mesh
        collisionTasks[key] = Task { @MainActor [weak targetEntity] in
            let shape = await Task.detached(priority: .utility) { () -> ShapeResource? in
                guard !Task.isCancelled else { return nil }
                return try? await ShapeResource.generateStaticMesh(from: meshForCollision)
            }.value
            guard !Task.isCancelled, let shape else { return }
            targetEntity?.collision = CollisionComponent(shapes: [shape], isStatic: true)
        }
        let newTris = packet.indices.count / 3
        let oldTris = triangleCounts[key] ?? 0
        triangleCounts[key] = newTris
        runningTriangleTotal = max(0, runningTriangleTotal - oldTris + newTris)
    }

    private func subchunkPosition(for key: SubchunkKey) -> SIMD3<Float> {
        SIMD3<Float>(
            Float(key.cx * 16) - worldOrigin.x,
            Float(key.cy * 16) - worldOrigin.y,
            Float(key.cz * 16) - worldOrigin.z
        )
    }

    private func material(for layer: RenderLayer, rgb: UInt32 = 0xFFFFFF) -> RealityKit.Material {
        let base = baseMaterial(for: layer)
        if xrayFilter != .off {
            return base
        }
        let cacheKey = "\(layer.rawValue)_\(rgb)"
        if let cached = tintedMaterialCache[cacheKey] {
            return cached
        }

        let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
        let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
        let b = CGFloat(rgb & 0xFF) / 255.0

        // Prefer MaterialX ShaderGraphMaterial (`filtertype = "closest"`) for razor-sharp nearest-neighbor voxels!
        if let tex = atlasTexture {
            if layer == .translucent, var sg = voxelTranslucentShaderTemplate {
                let day = dayTintColor()
                var dr: CGFloat = 1, dg: CGFloat = 1, db: CGFloat = 1, da: CGFloat = 1
                day.getRed(&dr, green: &dg, blue: &db, alpha: &da)
                let combined = UIColor(red: dr * r, green: dg * g, blue: db * b, alpha: 1.0)
                try? sg.setParameter(name: "AtlasTexture", value: .textureResource(tex))
                try? sg.setParameter(name: "TintColor", value: .color(combined))
                try? sg.setParameter(name: "OpacityScale", value: .float(0.68))
                try? sg.setParameter(name: "Roughness", value: .float(0.22))
                sg.faceCulling = .none
                tintedMaterialCache[cacheKey] = sg
                return sg
            } else if var sg = voxelOpaqueShaderTemplate {
                let tintBase = layerBaseTint(for: layer)
                var br: CGFloat = 1, bg: CGFloat = 1, bb: CGFloat = 1, ba: CGFloat = 1
                tintBase.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
                let combined = UIColor(red: br * r, green: bg * g, blue: bb * b, alpha: 1.0)
                try? sg.setParameter(name: "AtlasTexture", value: .textureResource(tex))
                try? sg.setParameter(name: "TintColor", value: .color(combined))
                if layer == .emissive {
                    try? sg.setParameter(name: "EmissiveColor", value: .color(UIColor(red: 1.0, green: 0.90, blue: 0.72, alpha: 1.0)))
                    try? sg.setParameter(name: "EmissiveIntensity", value: .float(0.22))
                    try? sg.setParameter(name: "Roughness", value: .float(1.0))
                    sg.faceCulling = .none
                } else {
                    try? sg.setParameter(name: "EmissiveColor", value: .color(.black))
                    try? sg.setParameter(name: "EmissiveIntensity", value: .float(0.0))
                    try? sg.setParameter(name: "Roughness", value: .float(0.90))
                    // Keep cutout plants/crops & thin modded conduits/pipes/AE2 cables double-sided so crossed planes & inverted ISBRH quads never vanish
                    sg.faceCulling = (layer == .cutout || layer == .gtPipe || layer == .ae2Network) ? .none : .back
                }
                tintedMaterialCache[cacheKey] = sg
                return sg
            }
        }

        if var pbr = base as? PhysicallyBasedMaterial {
            if layer == .cutout || layer == .gtPipe || layer == .ae2Network {
                pbr.faceCulling = .none
            }
            if rgb != 0xFFFFFF {
                var br: CGFloat = 1, bg: CGFloat = 1, bb: CGFloat = 1, ba: CGFloat = 1
                pbr.baseColor.tint.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
                let combined = UIColor(red: br * r, green: bg * g, blue: bb * b, alpha: ba)
                let texParam: MaterialParameters.Texture? = atlasTexture.map { .init($0) }
                pbr.baseColor = PhysicallyBasedMaterial.BaseColor(tint: combined, texture: texParam)
            }
            tintedMaterialCache[cacheKey] = pbr
            return pbr
        }
        return base
    }

    private func dayTintColor() -> UIColor {
        switch timeOfDay {
        case .day: return UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        case .sunset: return UIColor(red: 1.0, green: 0.84, blue: 0.68, alpha: 1.0)
        case .night: return UIColor(red: 0.42, green: 0.48, blue: 0.68, alpha: 1.0)
        }
    }

    private func layerBaseTint(for layer: RenderLayer) -> UIColor {
        if layer == .emissive { return .white }
        return dayTintColor()
    }

    private func baseMaterial(for layer: RenderLayer) -> RealityKit.Material {
        switch xrayFilter {
        case .off:
            switch layer {
            case .translucent:
                return translucentMaterial
            case .emissive:
                return emissiveMaterial
            case .opaqueShaded:
                return opaqueShadedMaterial
            case .opaqueTorchlit:
                return opaqueTorchlitMaterial
            case .opaqueDark:
                return opaqueDarkMaterial
            default:
                return opaqueMaterial
            }
        case .euPower:
            return layer == .euPower ? infraHighlightMaterial : xrayDimmedMaterial
        case .gtPipes:
            return layer == .gtPipe ? infraHighlightMaterial : xrayDimmedMaterial
        case .ae2:
            return layer == .ae2Network ? infraHighlightMaterial : xrayDimmedMaterial
        }
    }

    private func applyXRayMaterials() {
        for (key, entity) in entities {
            let buckets = entityColorBuckets[key] ?? [0xFFFFFF]
            entity.model?.materials = buckets.map { material(for: key.layer, rgb: $0) }
        }
    }

    private func applyYCutaway() {
        for (key, entity) in entities {
            entity.isEnabled = Int(key.cy) <= maxSubchunkY
        }
    }
}
