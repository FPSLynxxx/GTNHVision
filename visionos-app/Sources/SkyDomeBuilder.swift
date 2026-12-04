import Foundation
import RealityKit
import CoreGraphics
import UIKit
import simd

/// Generates 360-degree equirectangular procedural sky textures (Day, Sunset, Night)
/// using premultipliedLast RGBA CGContext per visionOS/CoreGraphics requirements.
@MainActor
enum SkyDomeBuilder {
    private static var cachedTextures: [String: TextureResource] = [:]
    private static var cacheOrder: [String] = []
    private static let maxCachedTextures = 16

    static func cacheKey(forTicks ticks: Float, weather: WeatherKind, dimension: Int32 = 0) -> (key: String, bucket: Int) {
        let wrapped = ticks.truncatingRemainder(dividingBy: 24000.0)
        let normTicks = wrapped < 0 ? wrapped + 24000.0 : wrapped
        let bucket = Int(round(normTicks / 1500.0)) % 16

        let dimTheme: String
        if dimension == -1 { dimTheme = "nether" }
        else if dimension == 1 || dimension < -1 { dimTheme = "space" }
        else { dimTheme = "ow_b\(bucket)_\(weather.rawValue)" }
        return (dimTheme, bucket)
    }

    /// Exact horizon color (`elev == 0`) matching `renderSkyCGImage` for the same 1500-tick solar bucket,
    /// weather, and dimension so `StockDhLod`/`StockDhLodFar` fog dissolves seamlessly into `StockSkyDome`.
    nonisolated static func horizonColor(forTicks ticks: Float, weather: WeatherKind, dimension: Int32 = 0) -> UIColor {
        if dimension == -1 {
            return UIColor(red: 0.28, green: 0.06, blue: 0.05, alpha: 1.0)
        }
        if dimension == 1 || dimension < -1 {
            return UIColor(red: 0.05, green: 0.05, blue: 0.10, alpha: 1.0)
        }
        let wrapped = ticks.truncatingRemainder(dividingBy: 24000.0)
        let normTicks = wrapped < 0 ? wrapped + 24000.0 : wrapped
        let bucket = Int(round(normTicks / 1500.0)) % 16
        let bucketTicks = Float(bucket) * 1500.0
        let angle = (bucketTicks / 24000.0) * Float.pi * 2.0
        let sunElev = sin(angle)
        let overcast: Float = (weather == .storm ? 0.72 : (weather == .rain || weather == .snow ? 0.48 : 0.0))

        let dayFactor = min(max((sunElev + 0.12) / 0.42, 0.0), 1.0)
        let duskFactor = max(0.0, 1.0 - abs(sunElev) / 0.34) * (1.0 - overcast * 0.65)

        // Exact horizon (`elev = 0 -> t = 0`) base palette from `continuousSkyColor`
        var r = mix(0.08, 0.74, dayFactor)
        var g = mix(0.11, 0.86, dayFactor)
        var b = mix(0.22, 0.98, dayFactor)
        r = mix(r, 0.96, duskFactor * 0.72)
        g = mix(g, 0.46, duskFactor * 0.72)
        b = mix(b, 0.24, duskFactor * 0.72)

        if overcast > 0.01 {
            let luma = (r * 0.3 + g * 0.59 + b * 0.11) * (1.0 - overcast * 0.48)
            r = mix(r, luma * 0.92, overcast)
            g = mix(g, luma * 0.95, overcast)
            b = mix(b, luma * 1.05, overcast)
        }
        return UIColor(
            red: CGFloat(min(max(r, 0.0), 1.0)),
            green: CGFloat(min(max(g, 0.0), 1.0)),
            blue: CGFloat(min(max(b, 0.0), 1.0)),
            alpha: 1.0
        )
    }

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
    /// (`1500` ticks = 1.5 in-game hours per bucket) × weather. Prefer `makeSkyTextureAsync` at runtime to avoid main-thread stalls.
    static func makeSkyTexture(forTicks ticks: Float, weather: WeatherKind, dimension: Int32 = 0) -> TextureResource? {
        let (dimTheme, bucket) = cacheKey(forTicks: ticks, weather: weather, dimension: dimension)
        if let cached = cachedTextures[dimTheme] {
            return cached
        }
        guard let cgImage = renderSkyCGImage(bucket: bucket, weather: weather, dimension: dimension) else {
            return nil
        }
        return insertTexture(cgImage: cgImage, key: dimTheme)
    }

    /// Async off-main-thread sky dome texture builder so solar bucket transitions never stall 90 fps stereo rendering.
    static func makeSkyTextureAsync(forTicks ticks: Float, weather: WeatherKind, dimension: Int32 = 0) async -> TextureResource? {
        let (dimTheme, bucket) = cacheKey(forTicks: ticks, weather: weather, dimension: dimension)
        if let cached = cachedTextures[dimTheme] {
            return cached
        }
        let cgImage: CGImage? = await Task.detached(priority: .utility) {
            Self.renderSkyCGImage(bucket: bucket, weather: weather, dimension: dimension)
        }.value
        guard let cgImage else { return nil }
        if let cached = cachedTextures[dimTheme] {
            return cached
        }
        return insertTexture(cgImage: cgImage, key: dimTheme)
    }

    private static func insertTexture(cgImage: CGImage, key: String) -> TextureResource? {
        guard let tex = try? TextureResource(image: cgImage, options: .init(semantic: .color)) else {
            return nil
        }
        if cachedTextures[key] == nil {
            cacheOrder.append(key)
        }
        cachedTextures[key] = tex
        while cacheOrder.count > maxCachedTextures {
            let oldest = cacheOrder.removeFirst()
            cachedTextures.removeValue(forKey: oldest)
        }
        return tex
    }

    nonisolated private static func renderSkyCGImage(bucket: Int, weather: WeatherKind, dimension: Int32) -> CGImage? {
        let w = 512
        let h = 256
        var pixels = [UInt8](repeating: 255, count: w * h * 4)

        let bucketTicks = Float(bucket) * 1500.0
        let angle = (bucketTicks / 24000.0) * Float.pi * 2.0
        let sunElev = sin(angle) // +1 noon (6000), 0 sunrise/sunset (0/12000), -1 midnight (18000)
        // Smooth 3D solar direction on the east-west celestial arc (zero horizon discontinuity)
        let sunDir = simd_normalize(SIMD3<Float>(cos(angle), sunElev, 0.18))
        let moonDir = -sunDir
        let overcast: Float = (weather == .storm ? 0.72 : (weather == .rain || weather == .snow ? 0.48 : 0.0))

        for y in 0..<h {
            // v = 0 at zenith (top), v = 1 at nadir (bottom); horizon is v = 0.5
            let v = Float(y) / Float(h - 1)
            let elev = (0.5 - v) * 2.0 // +1 zenith, 0 horizon, -1 nadir
            let theta = v * Float.pi
            let sinTheta = sin(theta)
            let cosTheta = cos(theta)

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
                    let phi = u * Float.pi * 2.0
                    let rayDir = SIMD3<Float>(sinTheta * cos(phi), cosTheta, sinTheta * sin(phi))
                    (r, g, b) = continuousSkyColor(rayDir: rayDir, sunDir: sunDir, moonDir: moonDir, elev: elev, sunElev: sunElev, overcast: overcast, x: x, y: y)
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
        return cgImage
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
        // Ensure snow reaches floor/eye level cleanly in 1:1 immersive mode (spawns ~6m above head)
        if weather == .snow {
            emitter.mainEmitter.lifeSpan = isTabletop ? 2.2 : 5.5
            emitter.speed = isTabletop ? 0.55 : 1.85
            emitter.mainEmitter.size = isTabletop ? 0.008 : 0.055
        } else {
            emitter.mainEmitter.lifeSpan = isTabletop ? 1.1 : 2.2
            emitter.speed = isTabletop ? 2.2 : 9.5
            emitter.mainEmitter.size = isTabletop ? 0.005 : 0.035
        }
        entity.components.set(emitter)
        entity.isEnabled = true
    }

    nonisolated private static func continuousSkyColor(
        rayDir: SIMD3<Float>,
        sunDir: SIMD3<Float>,
        moonDir: SIMD3<Float>,
        elev: Float,
        sunElev: Float,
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

        // Smooth 3D angular Sun disc along the continuous celestial arc
        if elev >= -0.05 && sunElev > -0.15 && overcast < 0.65 {
            let cosAng = max(-1.0, min(1.0, simd_dot(rayDir, sunDir)))
            let ang = acos(cosAng)
            if ang < 0.16 {
                let s = max(0.0, 1.0 - ang / 0.16) * (1.0 - overcast)
                let core = s * s
                r = min(1.0, r + core * 0.72)
                g = min(1.0, g + core * 0.60)
                b = min(1.0, b + core * 0.34)
            }
        }

        // Smooth 3D angular Moon disc on the opposite celestial hemisphere
        if elev >= 0.0 && nightFactor > 0.15 && overcast < 0.55 {
            let cosAng = max(-1.0, min(1.0, simd_dot(rayDir, moonDir)))
            let ang = acos(cosAng)
            if ang < 0.09 {
                let m = max(0.0, 1.0 - ang / 0.09) * nightFactor * (1.0 - overcast)
                r = min(1.0, mix(r, 0.90, m))
                g = min(1.0, mix(g, 0.94, m))
                b = min(1.0, mix(b, 1.00, m))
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
        // 10.5 km sky sphere clears all 6 Distant Horizons rings including 8km Tier 6 (~9.2 km radius + flying headroom);
        // visionOS RealityKit uses reverse-Z infinite far plane so large domes stay crisp with zero horizon clipping!
        let mesh = MeshResource.generateSphere(radius: 10500.0)
        var mat = UnlitMaterial(color: .white)
        mat.faceCulling = .none
        let dome = ModelEntity(mesh: mesh, materials: [mat])
        dome.name = "ProceduralSkyDome"
        return dome
    }

    nonisolated private static func mix(_ a: Float, _ b: Float, _ t: Float) -> Float {
        a + (b - a) * t
    }
}
