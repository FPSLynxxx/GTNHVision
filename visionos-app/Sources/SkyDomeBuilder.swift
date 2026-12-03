import Foundation
import RealityKit
import CoreGraphics
import simd

/// Generates 360-degree equirectangular procedural sky textures (Day, Sunset, Night)
/// using premultipliedLast RGBA CGContext per visionOS/CoreGraphics requirements.
@MainActor
enum SkyDomeBuilder {
    private static var cachedTextures: [String: TextureResource] = [:]

    static func makeSkyTexture(for time: TimeOfDay, dimension: Int32 = 0) -> TextureResource? {
        let ticks: Float
        switch time {
        case .day: ticks = 6000
        case .sunset: ticks = 12600
        case .night: ticks = 18000
        }
        return makeSkyTexture(forTicks: ticks, weather: .clear, dimension: dimension)
    }

    /// Generates & caches continuous-cycle equirectangular sky dome textures quantized into 16 smooth solar buckets
    /// (`1500` ticks = 1.5 in-game hours per bucket) × weather so real-time day/night cycles run at locked 90 fps!
    static func makeSkyTexture(forTicks ticks: Float, weather: WeatherKind, dimension: Int32 = 0) -> TextureResource? {
        let wrapped = ticks.truncatingRemainder(dividingBy: 24000.0)
        let normTicks = wrapped < 0 ? wrapped + 24000.0 : wrapped
        let bucket = Int(round(normTicks / 1500.0)) % 16

        let dimTheme: String
        if dimension == -1 { dimTheme = "nether" }
        else if dimension == 1 || dimension < -1 { dimTheme = "space" }
        else { dimTheme = "ow_b\(bucket)_\(weather.rawValue)" }

        if let cached = cachedTextures[dimTheme] {
            return cached
        }
        let w = 512
        let h = 256
        var pixels = [UInt8](repeating: 255, count: w * h * 4)

        let bucketTicks = Float(bucket) * 1500.0
        let angle = (bucketTicks / 24000.0) * Float.pi * 2.0
        let sunElev = sin(angle) // +1 noon (6000), 0 sunrise/sunset (0/12000), -1 midnight (18000)
        let overcast: Float = (weather == .storm ? 0.72 : (weather == .rain || weather == .snow ? 0.48 : 0.0))

        for y in 0..<h {
            // v = 0 at zenith (top), v = 1 at nadir (bottom); horizon is v = 0.5
            let v = Float(y) / Float(h - 1)
            let elev = (0.5 - v) * 2.0 // +1 zenith, 0 horizon, -1 nadir

            for x in 0..<w {
                let u = Float(x) / Float(w - 1)
                let (r, g, b): (Float, Float, Float)
                if dimension == -1 {
                    let t = abs(elev)
                    r = mix(0.28, 0.11, t)
                    g = mix(0.06, 0.02, t)
                    b = mix(0.05, 0.02, t)
                } else if dimension == 1 || dimension < -1 {
                    let t = abs(elev)
                    var sr = mix(0.05, 0.015, t)
                    var sg = mix(0.05, 0.02, t)
                    var sb = mix(0.10, 0.04, t)
                    let hash = (x &* 374761393 &+ y &* 668265263) & 0xFFFF
                    if hash < 42 {
                        let tw = Float(42 - hash) / 42.0
                        sr = min(1.0, sr + tw * 0.85)
                        sg = min(1.0, sg + tw * 0.88)
                        sb = min(1.0, sb + tw * 0.96)
                    }
                    r = sr; g = sg; b = sb
                } else {
                    (r, g, b) = continuousSkyColor(u: u, elev: elev, sunElev: sunElev, angle: angle, overcast: overcast, x: x, y: y)
                }
                let idx = (y * w + x) * 4
                pixels[idx] = UInt8(clamping: Int(r * 255.0))
                pixels[idx + 1] = UInt8(clamping: Int(g * 255.0))
                pixels[idx + 2] = UInt8(clamping: Int(b * 255.0))
                pixels[idx + 3] = 255
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                  width: w,
                  height: h,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: w * 4,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            return nil
        }

        let tex = try? TextureResource(image: cgImage, options: .init(semantic: .color))
        if let tex {
            if cachedTextures.count > 24 { cachedTextures.removeAll() }
            cachedTextures[dimTheme] = tex
        }
        return tex
    }

    /// Lightweight 90 fps RealityKit weather emitter (`ParticleEmitterComponent`) for Rain / Storm / Snow.
    static func configureWeatherEmitter(on entity: Entity, weather: WeatherKind, isTabletop: Bool) {
        if weather == .clear {
            entity.isEnabled = false
            entity.components.remove(ParticleEmitterComponent.self)
            return
        }
        var emitter = (weather == .snow) ? ParticleEmitterComponent.Presets.snow : ParticleEmitterComponent.Presets.rain
        let span: Float = isTabletop ? 1.4 : 18.0
        emitter.emitterShape = .plane
        emitter.emitterShapeSize = SIMD3<Float>(span, 0.05, span)
        emitter.birthLocation = .surface
        emitter.mainEmitter.birthRate = (weather == .storm ? 320 : (weather == .rain ? 190 : 120))
        emitter.mainEmitter.lifeSpan = isTabletop ? 1.1 : 2.2
        emitter.mainEmitter.size = isTabletop ? (weather == .snow ? 0.008 : 0.005) : (weather == .snow ? 0.06 : 0.035)
        emitter.speed = isTabletop ? (weather == .snow ? 0.45 : 2.2) : (weather == .snow ? 1.8 : 9.5)
        entity.components.set(emitter)
        entity.isEnabled = true
    }

    private static func continuousSkyColor(
        u: Float,
        elev: Float,
        sunElev: Float,
        angle: Float,
        overcast: Float,
        x: Int,
        y: Int
    ) -> (Float, Float, Float) {
        let dayFactor = min(max((sunElev + 0.12) / 0.42, 0.0), 1.0)
        let duskFactor = max(0.0, 1.0 - abs(sunElev) / 0.34) * (1.0 - overcast * 0.65)
        let nightFactor = max(0.0, min(1.0, (-sunElev + 0.05) / 0.35))

        let up = max(0.0, elev)
        let down = max(0.0, -elev)
        let t = pow(elev >= 0 ? up : down, 0.55)

        // Base day / dusk / night palette blend
        let dayR = mix(0.74, 0.30, t), dayG = mix(0.86, 0.58, t), dayB = mix(0.98, 0.98, t)
        let duskR = mix(0.96, 0.20, t), duskG = mix(0.46, 0.14, t), duskB = mix(0.24, 0.36, t)
        let nightR = mix(0.08, 0.02, t), nightG = mix(0.11, 0.03, t), nightB = mix(0.22, 0.08, t)

        var r = mix(nightR, dayR, dayFactor)
        var g = mix(nightG, dayG, dayFactor)
        var b = mix(nightB, dayB, dayFactor)
        r = mix(r, duskR, duskFactor * 0.72)
        g = mix(g, duskG, duskFactor * 0.72)
        b = mix(b, duskB, duskFactor * 0.72)

        // Overcast storm desaturation & darkening
        if overcast > 0.01 {
            let luma = (r * 0.3 + g * 0.59 + b * 0.11) * (1.0 - overcast * 0.48)
            r = mix(r, luma * 0.92, overcast)
            g = mix(g, luma * 0.95, overcast)
            b = mix(b, luma * 1.05, overcast)
        }

        // Moving Sun disc along the solar arc
        if elev >= -0.05 && sunElev > -0.15 && overcast < 0.65 {
            let sunU: Float = cos(angle) >= 0 ? 0.25 : 0.75
            let du = min(abs(u - sunU), 1.0 - abs(u - sunU))
            let de = elev - max(0.02, sunElev * 0.85)
            let dist = sqrt(du * du * 4.0 + de * de)
            if dist < 0.085 {
                let s = max(0.0, 1.0 - dist / 0.085) * (1.0 - overcast)
                r = min(1.0, r + s * 0.68)
                g = min(1.0, g + s * 0.58)
                b = min(1.0, b + s * 0.34)
            }
        }

        // Deterministic starfield fades in smoothly at night (hidden under heavy overcast)
        if nightFactor > 0.2 && up > 0.08 && overcast < 0.45 {
            let h = (x &* 374761393) ^ (y &* 668265263)
            let hash = ((h ^ (h >> 13)) &* 1274126177) & 0xFFF
            if hash > 4075 {
                let star: Float = (hash > 4088 ? 0.92 : 0.55) * nightFactor * (1.0 - overcast)
                r = max(r, star)
                g = max(g, star)
                b = max(b, min(1.0, star * 1.08))
            }
        }
        return (r, g, b)
    }

    static func makeSkyDomeEntity() -> ModelEntity {
        let mesh = MeshResource.generateSphere(radius: 120.0)
        var mat = UnlitMaterial(color: .white)
        mat.faceCulling = .none
        if let tex = makeSkyTexture(for: .day) {
            mat.color = .init(texture: .init(tex))
        }
        let dome = ModelEntity(mesh: mesh, materials: [mat])
        dome.name = "ProceduralSkyDome"
        return dome
    }

    private static func skyColor(u: Float, elev: Float, time: TimeOfDay, x: Int, y: Int) -> (Float, Float, Float) {
        let up = max(0.0, elev)
        let down = max(0.0, -elev)

        switch time {
        case .day:
            if elev >= 0 {
                // Classic crisp Minecraft sky blue -> bright misty horizon
                let t = pow(up, 0.55)
                var r = mix(0.74, 0.30, t)
                var g = mix(0.86, 0.58, t)
                var b = mix(0.98, 0.98, t)
                // Warm sun disc near u=0.25, elev=0.45
                let du = min(abs(u - 0.25), 1.0 - abs(u - 0.25))
                let de = elev - 0.45
                let dist = sqrt(du * du * 4.0 + de * de)
                if dist < 0.08 {
                    let s = max(0.0, 1.0 - dist / 0.08)
                    r = min(1.0, r + s * 0.65)
                    g = min(1.0, g + s * 0.58)
                    b = min(1.0, b + s * 0.35)
                }
                return (r, g, b)
            } else {
                let t = pow(down, 0.6)
                return (mix(0.68, 0.22, t), mix(0.78, 0.28, t), mix(0.90, 0.36, t))
            }

        case .sunset:
            if elev >= 0 {
                let t = pow(up, 0.5)
                var r = mix(0.96, 0.18, t)
                var g = mix(0.46, 0.14, t)
                var b = mix(0.24, 0.36, t)
                let du = min(abs(u - 0.20), 1.0 - abs(u - 0.20))
                let de = elev - 0.12
                let dist = sqrt(du * du * 4.0 + de * de)
                if dist < 0.10 {
                    let s = max(0.0, 1.0 - dist / 0.10)
                    r = min(1.0, r + s * 0.55)
                    g = min(1.0, g + s * 0.48)
                    b = min(1.0, b + s * 0.20)
                }
                return (r, g, b)
            } else {
                let t = pow(down, 0.55)
                return (mix(0.55, 0.10, t), mix(0.28, 0.08, t), mix(0.24, 0.14, t))
            }

        case .night:
            if elev >= 0 {
                let t = pow(up, 0.5)
                var r = mix(0.08, 0.02, t)
                var g = mix(0.11, 0.03, t)
                var b = mix(0.22, 0.08, t)
                // Deterministic crisp starfield
                let h = (x &* 374761393) ^ (y &* 668265263)
                let hash = ((h ^ (h >> 13)) &* 1274126177) & 0xFFF
                if hash > 4075 && up > 0.08 {
                    let star: Float = hash > 4088 ? 0.92 : 0.55
                    r = max(r, star)
                    g = max(g, star)
                    b = max(b, min(1.0, star + 0.08))
                }
                // Moon disc
                let du = min(abs(u - 0.72), 1.0 - abs(u - 0.72))
                let de = elev - 0.42
                let dist = sqrt(du * du * 4.0 + de * de)
                if dist < 0.055 {
                    return (0.90, 0.94, 1.0)
                }
                return (r, g, b)
            } else {
                let t = pow(down, 0.6)
                return (mix(0.06, 0.01, t), mix(0.08, 0.02, t), mix(0.15, 0.04, t))
            }
        }
    }

    private static func mix(_ a: Float, _ b: Float, _ t: Float) -> Float {
        a + (b - a) * t
    }
}
