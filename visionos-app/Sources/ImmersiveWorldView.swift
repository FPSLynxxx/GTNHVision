import SwiftUI
import RealityKit
import UIKit
import simd

struct ImmersiveWorldView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var profiler: PerfProfiler

    @State private var gestureTarget = Entity()
    @State private var dragStartOffset: SIMD3<Float>? = nil
    @State private var rotateStartYaw: Float? = nil
    @State private var rotateStartOffset: SIMD3<Float>? = nil
    @State private var frameSub: EventSubscription?
    @State private var skyDome: ModelEntity?
    @State private var sunLight: DirectionalLight?
    @State private var lastAppliedSky: TimeOfDay = .day

    var body: some View {
        RealityView { content, attachments in
            // 1. 360-degree Procedural Sky Dome (Day / Sunset / Night)
            let dome = SkyDomeBuilder.makeSkyDomeEntity()
            content.add(dome)
            skyDome = dome

            // 2. 1:1 scale base container (strictly level with horizon)
            let container = sceneManager.immersiveContainer
            container.transform = Transform(
                scale: SIMD3<Float>(repeating: 1.0),
                rotation: simd_quatf(angle: sceneManager.immersiveYawRadians, axis: SIMD3<Float>(0, 1, 0)),
                translation: sceneManager.immersiveFlyOffset
            )
            sceneManager.attachToImmersive()
            container.removeFromParent()
            content.add(container)

            // 2b. Invisible 360-degree hollow collision cage so pinch-move & double-pinch-rotate work in every direction
            gestureTarget.name = "ImmersiveGestureTarget"
            let d: Float = 40.0
            let span: Float = 82.0
            let thick: Float = 1.0
            let walls: [ShapeResource] = [
                ShapeResource.generateBox(width: span, height: span, depth: thick).offsetBy(translation: SIMD3<Float>(0, 0, -d)),
                ShapeResource.generateBox(width: span, height: span, depth: thick).offsetBy(translation: SIMD3<Float>(0, 0,  d)),
                ShapeResource.generateBox(width: thick, height: span, depth: span).offsetBy(translation: SIMD3<Float>(-d, 0, 0)),
                ShapeResource.generateBox(width: thick, height: span, depth: span).offsetBy(translation: SIMD3<Float>( d, 0, 0)),
                ShapeResource.generateBox(width: span, height: thick, depth: span).offsetBy(translation: SIMD3<Float>(0, -d, 0)),
                ShapeResource.generateBox(width: span, height: thick, depth: span).offsetBy(translation: SIMD3<Float>(0,  d, 0))
            ]
            gestureTarget.components.set(InputTargetComponent())
            gestureTarget.components.set(CollisionComponent(shapes: walls))
            content.add(gestureTarget)

            // 2c. Billboarded 3D Inspector Card floating directly above tapped machines in 1:1 space
            if let card = attachments.entity(for: "InspectorCard") {
                card.components.set(BillboardComponent())
                card.isEnabled = false
                sceneManager.immersiveContainer.addChild(card)
            }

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
        } update: { _, attachments in
            sceneManager.immersiveContainer.position = sceneManager.immersiveFlyOffset
            sceneManager.immersiveContainer.orientation = simd_quatf(
                angle: sceneManager.immersiveYawRadians,
                axis: SIMD3<Float>(0, 1, 0)
            )
            if let card = attachments.entity(for: "InspectorCard") {
                if card.parent !== sceneManager.immersiveContainer {
                    card.components.set(BillboardComponent())
                    sceneManager.immersiveContainer.addChild(card)
                }
                if let r = sceneManager.inspectedBlock {
                    let pos = sceneManager.localPositionInWorldRoot(x: r.x, y: r.y, z: r.z)
                    card.position = pos + SIMD3<Float>(0, 1.5, 0)
                    card.isEnabled = true
                } else if sceneManager.isLiveGuiOpen {
                    card.isEnabled = true
                } else {
                    card.isEnabled = false
                }
            }
            applySkyAndSun(force: false)
        } attachments: {
            Attachment(id: "InspectorCard") {
                if sceneManager.inspectedBlock != nil || sceneManager.isLiveGuiOpen {
                    InspectorCardView(
                        result: sceneManager.inspectedBlock,
                        liveGuiImage: sceneManager.liveGuiImage,
                        isLiveGuiOpen: sceneManager.isLiveGuiOpen,
                        isImmersive: true,
                        onOpenGui: {
                            if let r = sceneManager.inspectedBlock {
                                bridge.sendGuiOpen(x: r.x, y: r.y, z: r.z)
                            }
                        },
                        onCloseGui: { bridge.sendGuiClose() },
                        onGuiClick: { nx, ny, btn in bridge.sendGuiClick(nx: nx, ny: ny, button: btn) },
                        onFlyHere: {
                            if let r = sceneManager.inspectedBlock {
                                sceneManager.flyImmersiveTo(x: r.x, y: r.y, z: r.z)
                            }
                        },
                        onDismiss: { sceneManager.setInspectedBlock(nil) }
                    )
                }
            }
        }
        // Quick gaze + single pinch: VR Tap-to-Inspect any block in 1:1 space (tap sky to dismiss)
        .simultaneousGesture(
            SpatialTapGesture()
                .targetedToAnyEntity()
                .onEnded { value in
                    if value.entity.name == "ImmersiveGestureTarget" {
                        sceneManager.setInspectedBlock(nil)
                        return
                    }
                    let localPt = value.convert(value.location3D, from: .local, to: sceneManager.worldRoot)
                    let worldPt = sceneManager.worldCoordinates(
                        forWorldRootLocalPoint: SIMD3<Float>(Float(localPt.x), Float(localPt.y), Float(localPt.z))
                    )
                    bridge.sendInspectRequest(fx: worldPt.x, fy: worldPt.y, fz: worldPt.z)
                }
        )
        // 1-hand pinch & move: grab the 1:1 world and glide smoothly through your base
        .simultaneousGesture(
            DragGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    if dragStartOffset == nil {
                        dragStartOffset = sceneManager.immersiveFlyOffset
                    }
                    let d = value.convert(value.translation3D, from: .local, to: .scene)
                    let delta = SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                    let sensitivity: Float = 3.5
                    let start = dragStartOffset ?? sceneManager.immersiveFlyOffset
                    sceneManager.immersiveFlyOffset = start + delta * sensitivity
                }
                .onEnded { _ in
                    dragStartOffset = nil
                }
        )
        // 2-hand double-pinch & rotate: pivot the 1:1 world smoothly around your standing position
        .simultaneousGesture(
            RotateGesture3D(constrainedToAxis: .y)
                .targetedToAnyEntity()
                .onChanged { value in
                    if rotateStartYaw == nil {
                        rotateStartYaw = sceneManager.immersiveYawRadians
                        rotateStartOffset = sceneManager.immersiveFlyOffset
                    }
                    let sign: Double = value.rotation.axis.y >= 0 ? 1.0 : -1.0
                    let deltaYaw = Float(value.rotation.angle.radians * sign)
                    let rotQ = simd_quatf(angle: deltaYaw, axis: SIMD3<Float>(0, 1, 0))
                    let startOffset = rotateStartOffset ?? sceneManager.immersiveFlyOffset
                    sceneManager.immersiveYawRadians = (rotateStartYaw ?? 0.0) + deltaYaw
                    sceneManager.immersiveFlyOffset = rotQ.act(startOffset)
                }
                .onEnded { _ in
                    rotateStartYaw = nil
                    rotateStartOffset = nil
                }
        )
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
