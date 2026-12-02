import SwiftUI
import RealityKit
import UIKit
import simd

struct ImmersiveWorldView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var profiler: PerfProfiler

    @State private var frameSub: EventSubscription?
    @State private var skyDome: ModelEntity?
    @State private var sunLight: DirectionalLight?
    @State private var lastAppliedSky: TimeOfDay = .day

    var body: some View {
        RealityView { content in
            // 1. 360-degree Procedural Sky Dome (Day / Sunset / Night)
            let dome = SkyDomeBuilder.makeSkyDomeEntity()
            content.add(dome)
            skyDome = dome

            // 2. 1:1 scale base container (strictly level with horizon)
            let container = sceneManager.immersiveContainer
            container.transform = Transform(
                scale: SIMD3<Float>(repeating: 1.0),
                rotation: simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0)),
                translation: sceneManager.immersiveFlyOffset
            )
            sceneManager.attachToImmersive()
            container.removeFromParent()
            content.add(container)

            // 3. Dynamic Time-of-Day Sun DirectionalLight
            let sun = DirectionalLight()
            sun.name = "ImmersiveSun"
            content.add(sun)
            sunLight = sun
            applySkyAndSun(force: true)

            frameSub = content.subscribe(to: SceneEvents.Update.self) { event in
                profiler.recordFrame(
                    deltaTime: event.deltaTime,
                    activeMeshes: sceneManager.activeEntitiesCount,
                    activeTriangles: sceneManager.activeTriangles,
                    pendingMeshes: sceneManager.pendingMeshCount,
                    isImmersive: true,
                    xrayFilter: sceneManager.xrayFilter.rawValue,
                    maxY: (sceneManager.maxSubchunkY + 1) * 16
                )
            }
        } update: { _ in
            sceneManager.immersiveContainer.position = sceneManager.immersiveFlyOffset
            applySkyAndSun(force: false)
        }
        .onDisappear {
            frameSub?.cancel()
            frameSub = nil
            sceneManager.immersiveContainer.removeFromParent()
            sceneManager.isImmersiveOpen = false
            sceneManager.attachToDiorama()
        }
        .persistentSystemOverlays(.hidden)
    }

    private func applySkyAndSun(force: Bool) {
        let tod = sceneManager.timeOfDay
        if force || lastAppliedSky != tod {
            lastAppliedSky = tod
            if let dome = skyDome, let tex = SkyDomeBuilder.makeSkyTexture(for: tod) {
                var mat = UnlitMaterial(color: .white)
                mat.faceCulling = .none
                mat.color = .init(texture: .init(tex))
                dome.model?.materials = [mat]
            }
        }
        if let sun = sunLight {
            switch tod {
            case .day:
                sun.light.intensity = 2600
                sun.light.color = .white
                sun.look(at: .zero, from: SIMD3<Float>(12, 22, 10), relativeTo: nil)
            case .sunset:
                sun.light.intensity = 1800
                sun.light.color = UIColor(red: 1.0, green: 0.68, blue: 0.42, alpha: 1.0)
                sun.look(at: .zero, from: SIMD3<Float>(24, 6, 8), relativeTo: nil)
            case .night:
                sun.light.intensity = 550
                sun.light.color = UIColor(red: 0.55, green: 0.66, blue: 1.0, alpha: 1.0)
                sun.look(at: .zero, from: SIMD3<Float>(-14, 18, -10), relativeTo: nil)
            }
            if sceneManager.tabletopShadowsEnabled {
                sun.shadow = DirectionalLightComponent.Shadow(maximumDistance: 48.0, depthBias: 0.04)
            } else {
                sun.shadow = nil
            }
        }
    }
}
