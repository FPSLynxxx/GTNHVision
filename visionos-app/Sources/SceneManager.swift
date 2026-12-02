import Foundation
import RealityKit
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
    @Published var yawRadians: Float = 0.0
    @Published var isImmersiveOpen: Bool = false
    @Published var showPerfHud: Bool = true
    var pendingMeshCount: Int { pendingPackets.count }

    func resetDioramaView() {
        dioramaScale = 0.0068
        yawRadians = 0.0
    }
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
    private var triangleCounts: [SubchunkKey: Int] = [:]
    private var pendingPackets: [NearSubchunkPacket] = []
    private var drainTimer: Timer?

    // Shared materials (strictly <= 4 instances across the entire scene)
    private var opaqueMaterial: PhysicallyBasedMaterial = {
        var m = PhysicallyBasedMaterial()
        m.roughness = .init(floatLiteral: 0.90)
        m.metallic = .init(floatLiteral: 0.0)
        return m
    }()

    private var translucentMaterial: PhysicallyBasedMaterial = {
        var m = PhysicallyBasedMaterial()
        m.roughness = .init(floatLiteral: 0.25)
        m.metallic = .init(floatLiteral: 0.0)
        m.blending = .transparent(opacity: .init(scale: 0.58))
        return m
    }()

    private var xrayDimmedMaterial: PhysicallyBasedMaterial = {
        var m = PhysicallyBasedMaterial()
        m.roughness = .init(floatLiteral: 0.95)
        m.metallic = .init(floatLiteral: 0.0)
        m.blending = .transparent(opacity: .init(scale: 0.12))
        return m
    }()

    private var infraHighlightMaterial: UnlitMaterial = {
        UnlitMaterial(color: .white)
    }()

    private var worldOrigin: SIMD3<Float> = .zero

    init() {
        worldRoot.name = "GTNHWorldRoot"
        dioramaContainer.name = "DioramaContainer"
        immersiveContainer.name = "FullScaleContainer"
        dioramaContainer.addChild(worldRoot)
        // Drain up to 6 subchunk mesh uploads per tick (~60Hz) to avoid 90fps frame spikes
        drainTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.flushPendingMeshes(limit: 6)
            }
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
        }
    }

    func installAtlas(pngData: Data) {
        guard let uiImage = UIImage(data: pngData),
              let cgImage = uiImage.cgImage,
              let texture = try? TextureResource(image: cgImage, options: .init(semantic: .color)) else {
            return
        }

        let baseColor = PhysicallyBasedMaterial.BaseColor(texture: .init(texture))
        opaqueMaterial.baseColor = baseColor
        translucentMaterial.baseColor = baseColor
        xrayDimmedMaterial.baseColor = baseColor
        infraHighlightMaterial.color = .init(texture: .init(texture))

        // Re-apply updated shared materials to any already-mounted entities
        applyXRayMaterials()
    }

    func enqueueSubchunk(_ packet: NearSubchunkPacket) {
        pendingPackets.append(packet)
    }

    func clearWorld() {
        pendingPackets.removeAll()
        for (_, entity) in entities {
            entity.removeFromParent()
        }
        entities.removeAll()
        triangleCounts.removeAll()
        activeEntitiesCount = 0
        activeTriangles = 0
    }

    private func flushPendingMeshes(limit: Int) {
        guard !pendingPackets.isEmpty else { return }
        let count = min(limit, pendingPackets.count)
        let batch = pendingPackets.prefix(count)
        pendingPackets.removeFirst(count)

        var changed = false
        for packet in batch {
            applySubchunkPacket(packet)
            changed = true
        }
        if changed {
            activeEntitiesCount = entities.count
            activeTriangles = triangleCounts.values.reduce(0, +)
        }
    }

    private func applySubchunkPacket(_ packet: NearSubchunkPacket) {
        let key = packet.key
        if packet.indices.isEmpty {
            if let existing = entities.removeValue(forKey: key) {
                existing.removeFromParent()
            }
            triangleCounts.removeValue(forKey: key)
            return
        }

        var desc = MeshDescriptor(name: "sc_\(key.cx)_\(key.cy)_\(key.cz)_\(key.layer.rawValue)")
        desc.positions = MeshBuffer(packet.positions)
        desc.normals = MeshBuffer(packet.normals)
        desc.textureCoordinates = MeshBuffer(packet.uvs)
        desc.primitives = .triangles(packet.indices)

        guard let mesh = try? MeshResource.generate(from: [desc]) else {
            return
        }

        let mat = material(for: key.layer)
        if let existing = entities[key] {
            existing.model?.mesh = mesh
            existing.model?.materials = [mat]
        } else {
            let entity = ModelEntity(mesh: mesh, materials: [mat])
            entity.position = subchunkPosition(for: key)
            entity.isEnabled = Int(key.cy) <= maxSubchunkY
            worldRoot.addChild(entity)
            entities[key] = entity
        }
        triangleCounts[key] = packet.indices.count / 3
    }

    private func subchunkPosition(for key: SubchunkKey) -> SIMD3<Float> {
        SIMD3<Float>(
            Float(key.cx * 16) - worldOrigin.x,
            Float(key.cy * 16) - worldOrigin.y,
            Float(key.cz * 16) - worldOrigin.z
        )
    }

    private func material(for layer: RenderLayer) -> RealityKit.Material {
        switch xrayFilter {
        case .off:
            switch layer {
            case .translucent:
                return translucentMaterial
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
            entity.model?.materials = [material(for: key.layer)]
        }
    }

    private func applyYCutaway() {
        for (key, entity) in entities {
            entity.isEnabled = Int(key.cy) <= maxSubchunkY
        }
    }
}
