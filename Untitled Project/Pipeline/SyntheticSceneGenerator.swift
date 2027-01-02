import Foundation
import CoreGraphics
import simd

/// Generates a rich HDR linear floating-point scene and matching depth map (meters)
/// for Simulator capture, Debug Lab toggling, and automated pipeline testing.
nonisolated struct LinearDepthMap: Sendable {
    let width: Int
    let height: Int
    let depthMeters: [Float]

    func resized(width targetWidth: Int, height targetHeight: Int, fallbackMeters: Float) -> [Float]? {
        guard width > 0, height > 0, targetWidth > 0, targetHeight > 0,
              depthMeters.count == width * height else { return nil }

        var result = [Float](repeating: fallbackMeters, count: targetWidth * targetHeight)
        for y in 0..<targetHeight {
            let sourceY = min(height - 1, y * height / targetHeight)
            for x in 0..<targetWidth {
                let sourceX = min(width - 1, x * width / targetWidth)
                let depth = depthMeters[sourceY * width + sourceX]
                result[y * targetWidth + x] = depth.isFinite && depth > 0 ? depth : fallbackMeters
            }
        }
        return result
    }
}

nonisolated struct SyntheticLinearScene: Sendable {
    let width: Int
    let height: Int
    /// Linear RGBA Float32 pixels (scene-referred, 0.18 = middle gray, bright bulbs > 4.0).
    let rgbaFloat32: [Float]
    /// Depth in meters per pixel (0.6m foreground ... 12.0m distant sky/neon).
    let depthMeters: [Float]

    func replacingDepthMap(_ depthMap: LinearDepthMap?, fallbackMeters: Float) -> SyntheticLinearScene {
        let resizedDepth = depthMap?.resized(width: width, height: height, fallbackMeters: fallbackMeters)
            ?? [Float](repeating: fallbackMeters, count: width * height)
        return SyntheticLinearScene(
            width: width,
            height: height,
            rgbaFloat32: rgbaFloat32,
            depthMeters: resizedDepth
        )
    }

    var meanLuminance: Float {
        var sum: Double = 0
        let count = width * height
        guard count > 0 else { return 0.18 }
        for i in stride(from: 0, to: count * 4, by: 4) {
            sum += Double(0.2126 * rgbaFloat32[i] + 0.7152 * rgbaFloat32[i + 1] + 0.0722 * rgbaFloat32[i + 2])
        }
        return Float(sum / Double(count))
    }
}

nonisolated enum SyntheticSceneGenerator {
    static func makeTestScene(width: Int = 640, height: Int = 426) -> SyntheticLinearScene {
        var pixels = [Float](repeating: 0.0, count: width * height * 4)
        var depths = [Float](repeating: 8.0, count: width * height)

        let bulbs: [(SIMD2<Float>, Float, SIMD3<Float>, Float)] = [
            // (uv, radius, HDR linear color, depthMeters)
            (SIMD2<Float>(0.18, 0.24), 0.022, SIMD3<Float>(6.5, 4.4, 2.2), 10.0), // warm tungsten globe
            (SIMD2<Float>(0.82, 0.22), 0.018, SIMD3<Float>(5.5, 5.8, 7.0), 11.0), // cool streetlamp
            (SIMD2<Float>(0.73, 0.34), 0.015, SIMD3<Float>(6.8, 1.4, 1.0), 9.0),  // crimson neon dot
            (SIMD2<Float>(0.29, 0.42), 0.011, SIMD3<Float>(4.8, 3.6, 1.9), 7.5),  // distant bokeh point
            (SIMD2<Float>(0.86, 0.46), 0.012, SIMD3<Float>(3.2, 5.2, 6.2), 8.5),  // cyan sign specular
        ]

        // Simple deterministic architectural + portrait-like color scene
        for y in 0..<height {
            let v = (Float(y) + 0.5) / Float(height)
            for x in 0..<width {
                let u = (Float(x) + 0.5) / Float(width)
                let idx = (y * width + x)
                let p = idx * 4

                // Dusk sky gradient -> warm horizon -> dark asphalt ground
                var color: SIMD3<Float>
                var depth: Float = 12.0

                if v < 0.62 {
                    let t = v / 0.62
                    let zenith = SIMD3<Float>(0.025, 0.048, 0.135)
                    let horizon = SIMD3<Float>(0.42, 0.21, 0.11)
                    color = simd_mix(zenith, horizon, SIMD3<Float>(repeating: pow(t, 1.6)))
                    depth = 12.0
                } else {
                    let t = (v - 0.62) / 0.38
                    let farGround = SIMD3<Float>(0.08, 0.075, 0.07)
                    let nearGround = SIMD3<Float>(0.03, 0.028, 0.026)
                    color = simd_mix(farGround, nearGround, SIMD3<Float>(repeating: t))
                    depth = 10.0 - t * 8.2
                }

                // Midground warm building facade with lit windows (tests CA, distortion, straight lines)
                if u > 0.07 && u < 0.44 && v > 0.28 && v < 0.66 {
                    color = SIMD3<Float>(0.18, 0.15, 0.13)
                    depth = 6.2
                    let wu = (u - 0.09) / 0.33
                    let wv = (v - 0.31) / 0.30
                    if wu >= 0 && wu <= 1 && wv >= 0 && wv <= 1 {
                        let gx = (wu * 4.0).truncatingRemainder(dividingBy: 1.0)
                        let gy = (wv * 3.0).truncatingRemainder(dividingBy: 1.0)
                        if gx > 0.18 && gx < 0.82 && gy > 0.18 && gy < 0.78 {
                            let isLit = (Int(wu * 4) + Int(wv * 3) * 2) % 3 != 0
                            color = isLit ? SIMD3<Float>(1.35, 0.82, 0.34) : SIMD3<Float>(0.04, 0.06, 0.09)
                        }
                    }
                }

                // Vertical dark lamppost / edge line near right edge (reveals CA & distortion)
                if abs(u - 0.88) < 0.008 && v > 0.16 && v < 0.78 {
                    color = SIMD3<Float>(0.015, 0.015, 0.018)
                    depth = 4.5
                }

                // Classic film grid lines near edges (subtle architectural mullions)
                let edgeGrid = abs(u - 0.12) < 0.0025 || abs(u - 0.88) < 0.0025 || abs(v - 0.15) < 0.003
                if edgeGrid && v < 0.62 {
                    color *= 0.45
                }

                // Foreground subject: stylized sunlit mannequin bust + warm skin tone sphere at 1.9m
                let aspect = Float(width) / Float(height)
                let headCenter = SIMD2<Float>(0.52, 0.44)
                let headVec = SIMD2<Float>((u - headCenter.x) * aspect, v - headCenter.y)
                let headR = simd_length(headVec)
                if headR < 0.115 {
                    let nz = sqrt(max(0.0, 1.0 - (headR / 0.115) * (headR / 0.115)))
                    let normal = simd_normalize(SIMD3<Float>(headVec.x / 0.115, -headVec.y / 0.115, nz))
                    let keyLight = simd_normalize(SIMD3<Float>(-0.55, 0.45, 0.70))
                    let diff = max(0.0, simd_dot(normal, keyLight))
                    let rim = pow(max(0.0, 1.0 - nz), 3.0) * 0.42
                    let skinBase = SIMD3<Float>(0.42, 0.25, 0.17)
                    color = skinBase * (0.14 + diff * 1.15) + SIMD3<Float>(0.95, 0.68, 0.45) * rim
                    depth = 1.95
                }

                // Shoulders / olive wool jacket
                let shoulderVec = SIMD2<Float>((u - 0.52) * aspect * 0.56, (v - 0.73))
                if simd_length(shoulderVec) < 0.21 {
                    let shade = max(0.15, 0.85 - shoulderVec.x * 1.4 - abs(shoulderVec.y) * 0.8)
                    color = SIMD3<Float>(0.09, 0.14, 0.10) * shade
                    depth = 2.0
                }

                // Foreground miniature color checker & grayscale step wedge along bottom
                if v > 0.83 && v < 0.94 && u > 0.14 && u < 0.86 {
                    let patchT = (u - 0.14) / 0.72
                    let patchIdx = min(7, Int(patchT * 8.0))
                    let localU = (patchT * 8.0).truncatingRemainder(dividingBy: 1.0)
                    if localU > 0.08 && localU < 0.92 {
                        let swatches: [SIMD3<Float>] = [
                            SIMD3<Float>(0.025, 0.025, 0.025), // shadow black
                            SIMD3<Float>(0.18, 0.18, 0.18),    // 18% gray
                            SIMD3<Float>(0.72, 0.72, 0.72),    // highlight white
                            SIMD3<Float>(0.55, 0.10, 0.08),    // crimson
                            SIMD3<Float>(0.10, 0.42, 0.14),    // foliage green
                            SIMD3<Float>(0.08, 0.18, 0.56),    // cobalt blue
                            SIMD3<Float>(0.68, 0.52, 0.10),    // ochre gold
                            SIMD3<Float>(0.38, 0.23, 0.16),    // skin midtone
                        ]
                        color = swatches[patchIdx]
                        depth = 1.4
                    } else {
                        color = SIMD3<Float>(0.03, 0.03, 0.03)
                        depth = 1.4
                    }
                }

                // High-EV practical lamps for halation, bloom, bokeh & diffraction starbursts
                for (center, radius, emission, bulbDepth) in bulbs {
                    let d = simd_length(SIMD2<Float>((u - center.x) * aspect, v - center.y))
                    if d < radius {
                        let core = 1.0 - (d / radius)
                        color += emission * (0.45 + 0.55 * core * core)
                        depth = min(depth, bulbDepth)
                    } else if d < radius * 2.5 {
                        let fall = max(0.0, 1.0 - (d - radius) / (radius * 1.5))
                        color += emission * (fall * fall * 0.16)
                    }
                }

                // Subtle high-frequency texture so corner softness / grain / sharpness are visible
                let micro = sin(u * 290.0) * sin(v * 210.0) * 0.004
                color = max(SIMD3<Float>(repeating: 0.001), color + SIMD3<Float>(repeating: micro))

                pixels[p] = color.x
                pixels[p + 1] = color.y
                pixels[p + 2] = color.z
                pixels[p + 3] = 1.0
                depths[idx] = depth
            }
        }

        return SyntheticLinearScene(width: width, height: height, rgbaFloat32: pixels, depthMeters: depths)
    }

    static func makeSRGBPreviewImage(from scene: SyntheticLinearScene) -> CGImage? {
        let count = scene.width * scene.height
        var bytes = [UInt8](repeating: 255, count: count * 4)
        for i in 0..<count {
            let p = i * 4
            let r = PipelineMath.linearToSRGB(scene.rgbaFloat32[p] / (1.0 + scene.rgbaFloat32[p]))
            let g = PipelineMath.linearToSRGB(scene.rgbaFloat32[p + 1] / (1.0 + scene.rgbaFloat32[p + 1]))
            let b = PipelineMath.linearToSRGB(scene.rgbaFloat32[p + 2] / (1.0 + scene.rgbaFloat32[p + 2]))
            bytes[p] = UInt8(max(0, min(255, Int((r * 255.0).rounded()))))
            bytes[p + 1] = UInt8(max(0, min(255, Int((g * 255.0).rounded()))))
            bytes[p + 2] = UInt8(max(0, min(255, Int((b * 255.0).rounded()))))
        }
        return makeCGImage(rgba8: bytes, width: scene.width, height: scene.height)
    }

    static func makeCGImage(rgba8: [UInt8], width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let provider = CGDataProvider(data: Data(rgba8) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
