import Foundation
import Metal
import CoreImage
import CoreGraphics
import simd

struct FilmCurveGPU {
    var dMin: Float
    var dMax: Float
    var gamma: Float
    var toe: Float
    var shoulder: Float
    var exposureOffset: Float
    var pad0: Float = 0
    var pad1: Float = 0

    init(_ c: ChannelCurve) {
        self.dMin = c.dMin
        self.dMax = c.dMax
        self.gamma = c.gamma
        self.toe = c.toe
        self.shoulder = c.shoulder
        self.exposureOffset = c.exposureOffset
    }
}

struct FilmUniforms {
    var spectralRow0: SIMD4<Float>
    var spectralRow1: SIMD4<Float>
    var spectralRow2: SIMD4<Float>

    var crosstalkRow0: SIMD4<Float>
    var crosstalkRow1: SIMD4<Float>
    var crosstalkRow2: SIMD4<Float>

    var scannerRow0: SIMD4<Float>
    var scannerRow1: SIMD4<Float>
    var scannerRow2: SIMD4<Float>

    var redCurve: FilmCurveGPU
    var greenCurve: FilmCurveGPU
    var blueCurve: FilmCurveGPU

    var orangeMask: SIMD4<Float>
    var halationTint: SIMD4<Float>
    var halationParams: SIMD4<Float>
    var reciprocityShift: SIMD4<Float>
    var grainParams: SIMD4<Float>
    var grainExtra: SIMD4<Float>

    var lensDistort: SIMD4<Float>
    var lensVignette: SIMD4<Float>
    var lensFlare: SIMD4<Float>
    var lensBloom: SIMD4<Float>

    var apertureParams: SIMD4<Float>
    var shutterParams: SIMD4<Float>
    var motionAndScan: SIMD4<Float>

    var flags0: SIMD4<Float>
    var flags1: SIMD4<Float>
    var flags2: SIMD4<Float>
    var flags3: SIMD4<Float>
}

/// GPU-accelerated linear-light 35mm film simulation engine using Metal compute shaders.
final class MetalFilmPipeline: @unchecked Sendable {
    let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let library: MTLLibrary?
    private var stage1Pipeline: MTLComputePipelineState?
    private let ciContext: CIContext

    var isMetalAvailable: Bool {
        device != nil && stage1Pipeline != nil
    }

    init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        let defaultLib = dev?.makeDefaultLibrary()
        if let defaultLib, defaultLib.makeFunction(name: "filmStage1Develop") != nil {
            self.library = defaultLib
        } else if let dev {
            let opts = MTLCompileOptions()
            opts.mathMode = .fast
            do {
                self.library = try dev.makeLibrary(source: FilmPipelineShaderSource.metalSource, options: opts)
            } catch {
                NSLog("Halide Roll could not compile its Metal film shader: %@", String(describing: error))
                self.library = nil
            }
        } else {
            self.library = nil
        }
        if let dev {
            self.ciContext = CIContext(mtlDevice: dev, options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB) ?? NSNull()])
        } else {
            self.ciContext = CIContext()
        }
        buildPipelines()
    }

    private func buildPipelines() {
        guard let device, let library else { return }
        guard let function = library.makeFunction(name: "filmStage1Develop") else {
            NSLog("Halide Roll could not find the film development Metal kernel.")
            return
        }
        do {
            stage1Pipeline = try device.makeComputePipelineState(function: function)
        } catch {
            NSLog("Halide Roll could not create its Metal film pipeline: %@", String(describing: error))
        }
    }

    func makeUniforms(
        film: FilmStock,
        lens: LensProfile,
        settings: CameraSettings,
        toggles: EffectToggles,
        meteredEV100: Float,
        frameSeed: Float,
        motionVector: SIMD2<Float> = .zero
    ) -> FilmUniforms {
        let deltaStops = PipelineMath.exposureDeltaStops(selected: settings, meteredEV100: meteredEV100)
        let exposureGain = PipelineMath.linearExposureGain(deltaStops: deltaStops)
        let recLoss = PipelineMath.reciprocityStopLoss(shutterSeconds: settings.shutterSeconds, params: film.reciprocity)
        let recShift = PipelineMath.reciprocityColorShift(shutterSeconds: settings.shutterSeconds, params: film.reciprocity)
        let sbStrength = PipelineMath.starburstStrength(aperture: settings.aperture)

        let rawOnly = toggles == .rawLinearOnly
        let lensOn = toggles.lensEffects && !rawOnly
        let apOn = toggles.apertureEffects && !rawOnly
        let shOn = toggles.shutterEffects && !rawOnly

        return FilmUniforms(
            spectralRow0: row(film.spectralMatrix, 0),
            spectralRow1: row(film.spectralMatrix, 3),
            spectralRow2: row(film.spectralMatrix, 6),
            crosstalkRow0: row(film.crosstalkMatrix, 0),
            crosstalkRow1: row(film.crosstalkMatrix, 3),
            crosstalkRow2: row(film.crosstalkMatrix, 6),
            scannerRow0: row(film.scannerMatrix, 0),
            scannerRow1: row(film.scannerMatrix, 3),
            scannerRow2: row(film.scannerMatrix, 6),
            redCurve: FilmCurveGPU(film.curves.red),
            greenCurve: FilmCurveGPU(film.curves.green),
            blueCurve: FilmCurveGPU(film.curves.blue),
            orangeMask: SIMD4<Float>(film.orangeMaskSIMD, 0),
            halationTint: SIMD4<Float>(film.halation.tintSIMD, film.halation.strength),
            halationParams: SIMD4<Float>(film.halation.threshold, film.halation.radius, film.halation.enabled ? 1 : 0, 0),
            reciprocityShift: SIMD4<Float>(recShift, recLoss),
            grainParams: SIMD4<Float>(film.grain.baseAmount, film.grain.size, film.grain.colorVariation, film.grain.densityPeak),
            grainExtra: SIMD4<Float>(film.grain.densityWidth, Float(settings.iso), frameSeed, film.isMonochrome ? 1 : 0),
            lensDistort: SIMD4<Float>(lens.distortionK1, lens.distortionK2, lens.cornerSoftness, lens.chromaticAberration),
            lensVignette: SIMD4<Float>(lens.vignetteStrength, lens.vignettePower, settings.aperture, lens.maxAperture),
            lensFlare: SIMD4<Float>(lens.flareTintSIMD, lens.flareIntensity),
            lensBloom: SIMD4<Float>(lens.bloomStrength, lens.bloomThreshold, Float(lens.ghostCount), lens.coatingWarmth),
            apertureParams: SIMD4<Float>(lens.focalLengthMM, settings.focusDistanceMeters, Float(lens.bladeCount), sbStrength),
            shutterParams: SIMD4<Float>(exposureGain, settings.pushPullStops, film.type == .slide ? 1 : 0, film.scannerContrast),
            motionAndScan: SIMD4<Float>(motionVector.x, motionVector.y, film.scannerWarmth, 0),
            flags0: SIMD4<Float>(
                (lensOn && toggles.distortion) ? 1 : 0,
                (lensOn && toggles.cornerSoftness) ? 1 : 0,
                (lensOn && toggles.vignetting) ? 1 : 0,
                (lensOn && toggles.chromaticAberration) ? 1 : 0
            ),
            flags1: SIMD4<Float>(
                (lensOn && toggles.flareAndBloom) ? 1 : 0,
                (apOn && toggles.depthOfField) ? 1 : 0,
                (apOn && toggles.starbursts) ? 1 : 0,
                (shOn && toggles.motionBlur) ? 1 : 0
            ),
            flags2: SIMD4<Float>(
                (toggles.filmExposure && !rawOnly) ? 1 : 0,
                (toggles.halation && !rawOnly) ? 1 : 0,
                (toggles.filmResponse && !rawOnly) ? 1 : 0,
                (toggles.reciprocityFailure && !rawOnly) ? 1 : 0
            ),
            flags3: SIMD4<Float>(
                (toggles.crosstalk && !rawOnly) ? 1 : 0,
                (toggles.grain && !rawOnly) ? 1 : 0,
                (toggles.developmentAndScan && !rawOnly) ? 1 : 0,
                rawOnly ? 1 : 0
            )
        )
    }

    private func row(_ m: [Float], _ offset: Int) -> SIMD4<Float> {
        guard m.count == 9 else {
            return offset == 0 ? SIMD4(1, 0, 0, 0) : (offset == 3 ? SIMD4(0, 1, 0, 0) : SIMD4(0, 0, 1, 0))
        }
        return SIMD4<Float>(m[offset], m[offset + 1], m[offset + 2], 0)
    }

    /// Decodes a Bayer RAW DNG (or processed image data) linearly using CIRAWFilter.
    func decodeLinearScene(from imageData: Data, maxDimension: Int = 1024) -> SyntheticLinearScene? {
        var linearCI = linearRawImage(from: imageData, maxDimension: maxDimension)
        if linearCI == nil, let ci = CIImage(data: imageData) {
            let maxSide = max(ci.extent.width, ci.extent.height)
            let scale = maxSide > CGFloat(maxDimension) ? CGFloat(maxDimension) / maxSide : 1.0
            linearCI = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }

        guard let img = linearCI else { return nil }
        let width = max(1, Int(img.extent.width.rounded()))
        let height = max(1, Int(img.extent.height.rounded()))
        let linearCS = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) ?? CGColorSpaceCreateDeviceRGB()
        var floats = [Float](repeating: 0, count: width * height * 4)
        floats.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                ciContext.render(
                    img,
                    toBitmap: base,
                    rowBytes: width * 4 * MemoryLayout<Float>.size,
                    bounds: img.extent,
                    format: .RGBAf,
                    colorSpace: linearCS
                )
            }
        }
        return SyntheticLinearScene(
            width: width,
            height: height,
            rgbaFloat32: floats,
            depthMeters: [Float](repeating: 2.0, count: width * height)
        )
    }

    private func linearRawImage(from imageData: Data, maxDimension: Int?) -> CIImage? {
        guard let rawFilter = CIRAWFilter(imageData: imageData, identifierHint: nil) else { return nil }
        rawFilter.boostAmount = 0.0
        rawFilter.boostShadowAmount = 0.0
        rawFilter.localToneMapAmount = 0.0
        rawFilter.exposure = 0.0
        rawFilter.baselineExposure = 0.0
        rawFilter.isLensCorrectionEnabled = false
        rawFilter.isGamutMappingEnabled = false
        if rawFilter.isColorNoiseReductionSupported {
            rawFilter.colorNoiseReductionAmount = 0.0
        }
        if rawFilter.isLuminanceNoiseReductionSupported {
            rawFilter.luminanceNoiseReductionAmount = 0.0
        }
        if let maxDimension {
            let native = rawFilter.nativeSize
            if max(native.width, native.height) > CGFloat(maxDimension) {
                rawFilter.scaleFactor = Float(CGFloat(maxDimension) / max(native.width, native.height))
            }
        }
        return rawFilter.outputImage
    }

    func render(
        scene: SyntheticLinearScene,
        film: FilmStock,
        lens: LensProfile,
        settings: CameraSettings,
        toggles: EffectToggles,
        meteredEV100: Float,
        frameSeed: Float = 1.0,
        motionVector: SIMD2<Float> = .zero,
        temporalScenes: [SyntheticLinearScene] = []
    ) -> CGImage? {
        let shutterEffectsEnabled = toggles.shutterEffects && toggles.motionBlur && toggles != .rawLinearOnly
        let integratedScene = shutterEffectsEnabled
            ? integrateTemporalExposure(scene, priorScenes: temporalScenes, shutterSeconds: settings.shutterSeconds)
            : scene
        let rotationBlurVector = temporalScenes.count < 2 ? motionVector : .zero
        let processedScene = shutterEffectsEnabled
            ? applyMotionBlur(integratedScene, motionVector: rotationBlurVector, lens: lens, shutterSeconds: settings.shutterSeconds)
            : integratedScene

        guard let device, let commandQueue, let pipeline = stage1Pipeline else {
            return renderCPUFallback(
                scene: processedScene,
                film: film,
                lens: lens,
                settings: settings,
                toggles: toggles,
                meteredEV100: meteredEV100,
                frameSeed: frameSeed
            )
        }

        let w = processedScene.width
        let h = processedScene.height
        let inDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: w, height: h, mipmapped: false)
        inDesc.usage = [.shaderRead]
        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: w, height: h, mipmapped: false)
        depthDesc.usage = [.shaderRead]
        let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        outDesc.usage = [.shaderWrite]

        guard let inTex = device.makeTexture(descriptor: inDesc),
              let depthTex = device.makeTexture(descriptor: depthDesc),
              let outTex = device.makeTexture(descriptor: outDesc) else {
            return nil
        }

        processedScene.rgbaFloat32.withUnsafeBytes { rawPtr in
            if let base = rawPtr.baseAddress {
                inTex.replace(
                    region: MTLRegionMake2D(0, 0, w, h),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: w * 4 * MemoryLayout<Float>.size
                )
            }
        }

        let depthValues = processedScene.depthMeters.count == w * h
            ? processedScene.depthMeters
            : [Float](repeating: settings.focusDistanceMeters, count: w * h)
        depthValues.withUnsafeBytes { rawPtr in
            if let base = rawPtr.baseAddress {
                depthTex.replace(
                    region: MTLRegionMake2D(0, 0, w, h),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: w * MemoryLayout<Float>.size
                )
            }
        }

        var uniforms = makeUniforms(
            film: film,
            lens: lens,
            settings: settings,
            toggles: toggles,
            meteredEV100: meteredEV100,
            frameSeed: frameSeed,
            motionVector: motionVector
        )

        guard let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return nil
        }

        enc.setComputePipelineState(pipeline)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setTexture(depthTex, index: 2)
        enc.setBytes(&uniforms, length: MemoryLayout<FilmUniforms>.stride, index: 0)

        let tgW = min(16, pipeline.threadExecutionWidth)
        let tgH = max(1, pipeline.maxTotalThreadsPerThreadgroup / tgW)
        let tg = MTLSize(width: tgW, height: tgH, depth: 1)
        let grid = MTLSize(width: (w + tgW - 1) / tgW, height: (h + tgH - 1) / tgH, depth: 1)
        enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        var outBytes = [UInt8](repeating: 255, count: w * h * 4)
        outBytes.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                outTex.getBytes(base, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
        }
        return SyntheticSceneGenerator.makeCGImage(rgba8: outBytes, width: w, height: h)
    }

    func render(
        rawDNGData: Data,
        depthScene: SyntheticLinearScene,
        outputURL: URL,
        film: FilmStock,
        lens: LensProfile,
        settings: CameraSettings,
        meteredEV100: Float,
        frameSeed: Float
    ) throws -> Bool {
        guard let device,
              let commandQueue,
              let pipeline = stage1Pipeline,
              let image = linearRawImage(from: rawDNGData, maxDimension: nil) else {
            return false
        }

        let extent = image.extent.integral
        let width = Int(extent.width)
        let height = Int(extent.height)
        let (pixelCount, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        guard !pixelOverflow, width > 0, height > 0 else { return false }

        let inputDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: false
        )
        inputDescriptor.usage = [.shaderRead]
        inputDescriptor.storageMode = .private

        let hasDepth = depthScene.depthMeters.count == depthScene.width * depthScene.height
        let depthWidth = hasDepth ? depthScene.width : 1
        let depthHeight = hasDepth ? depthScene.height : 1
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r32Float,
            width: depthWidth,
            height: depthHeight,
            mipmapped: false
        )
        depthDescriptor.usage = [.shaderRead]
        depthDescriptor.storageMode = .shared

        let outputDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        outputDescriptor.usage = [.shaderWrite]
        outputDescriptor.storageMode = .private

        guard let inputTexture = device.makeTexture(descriptor: inputDescriptor),
              let depthTexture = device.makeTexture(descriptor: depthDescriptor),
              let outputTexture = device.makeTexture(descriptor: outputDescriptor),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return false
        }

        let depthValues = hasDepth
            ? depthScene.depthMeters
            : [settings.focusDistanceMeters]
        depthValues.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            depthTexture.replace(
                region: MTLRegionMake2D(0, 0, depthWidth, depthHeight),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: depthWidth * MemoryLayout<Float>.size
            )
        }

        let linearColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        let normalizedImage = image.transformed(
            by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
        )
        ciContext.render(
            normalizedImage,
            to: inputTexture,
            commandBuffer: commandBuffer,
            bounds: CGRect(origin: .zero, size: extent.size),
            colorSpace: linearColorSpace
        )

        var uniforms = makeUniforms(
            film: film,
            lens: lens,
            settings: settings,
            toggles: .allOn,
            meteredEV100: meteredEV100,
            frameSeed: frameSeed
        )
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return false }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(inputTexture, index: 0)
        encoder.setTexture(outputTexture, index: 1)
        encoder.setTexture(depthTexture, index: 2)
        encoder.setBytes(&uniforms, length: MemoryLayout<FilmUniforms>.stride, index: 0)

        let threadWidth = min(16, pipeline.threadExecutionWidth)
        let threadHeight = max(1, pipeline.maxTotalThreadsPerThreadgroup / threadWidth)
        let threadgroup = MTLSize(width: threadWidth, height: threadHeight, depth: 1)
        let grid = MTLSize(
            width: (width + threadWidth - 1) / threadWidth,
            height: (height + threadHeight - 1) / threadHeight,
            depth: 1
        )
        encoder.dispatchThreadgroups(grid, threadsPerThreadgroup: threadgroup)
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed,
              let outputImage = CIImage(
                mtlTexture: outputTexture,
                options: [.colorSpace: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()]
              ) else {
            return false
        }

        let outputColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        try ciContext.writeJPEGRepresentation(
            of: outputImage,
            to: outputURL,
            colorSpace: outputColorSpace,
            options: [:]
        )
        return true
    }

    private func integrateTemporalExposure(
        _ scene: SyntheticLinearScene,
        priorScenes: [SyntheticLinearScene],
        shutterSeconds: Float
    ) -> SyntheticLinearScene {
        guard shutterSeconds >= 0.1 else { return scene }
        let history = priorScenes.filter {
            $0.width == scene.width && $0.height == scene.height && $0.rgbaFloat32.count == scene.rgbaFloat32.count
        }
        guard !history.isEmpty else { return scene }

        let samples = history + [scene]
        let divisor = Float(samples.count)
        var pixels = scene.rgbaFloat32
        for index in stride(from: 0, to: pixels.count, by: 4) {
            var red: Float = 0
            var green: Float = 0
            var blue: Float = 0
            for sample in samples {
                red += sample.rgbaFloat32[index]
                green += sample.rgbaFloat32[index + 1]
                blue += sample.rgbaFloat32[index + 2]
            }
            pixels[index] = red / divisor
            pixels[index + 1] = green / divisor
            pixels[index + 2] = blue / divisor
        }

        return SyntheticLinearScene(
            width: scene.width,
            height: scene.height,
            rgbaFloat32: pixels,
            depthMeters: scene.depthMeters
        )
    }

    private func applyMotionBlur(
        _ scene: SyntheticLinearScene,
        motionVector: SIMD2<Float>,
        lens: LensProfile,
        shutterSeconds: Float
    ) -> SyntheticLinearScene {
        guard shutterSeconds > 1.0 / 120.0,
              motionVector.x.isFinite,
              motionVector.y.isFinite else { return scene }

        let focalLength = max(1, lens.focalLengthMM)
        let maxTravelUV: Float = 0.08
        let travel = SIMD2<Float>(
            max(-maxTravelUV, min(maxTravelUV, motionVector.x * shutterSeconds * focalLength / 36)),
            max(-maxTravelUV, min(maxTravelUV, motionVector.y * shutterSeconds * focalLength / 24))
        )
        let pixelTravel = simd_length(SIMD2<Float>(travel.x * Float(scene.width), travel.y * Float(scene.height)))
        guard pixelTravel >= 0.75 else { return scene }

        var sampleCount = min(15, max(3, Int(ceil(pixelTravel / 4)) + 1))
        if sampleCount.isMultiple(of: 2) { sampleCount += 1 }
        var pixels = scene.rgbaFloat32

        for y in 0..<scene.height {
            for x in 0..<scene.width {
                let uv = SIMD2<Float>(
                    Float(x) / Float(max(1, scene.width - 1)),
                    Float(y) / Float(max(1, scene.height - 1))
                )
                var accumulated = SIMD3<Float>(repeating: 0)
                for sample in 0..<sampleCount {
                    let time = Float(sample) / Float(sampleCount - 1) - 0.5
                    accumulated += sampleScene(scene, uv: uv + travel * time)
                }
                let index = (y * scene.width + x) * 4
                let rgb = accumulated / Float(sampleCount)
                pixels[index] = rgb.x
                pixels[index + 1] = rgb.y
                pixels[index + 2] = rgb.z
            }
        }

        return SyntheticLinearScene(
            width: scene.width,
            height: scene.height,
            rgbaFloat32: pixels,
            depthMeters: scene.depthMeters
        )
    }

    func renderCPUFallback(
        scene: SyntheticLinearScene,
        film: FilmStock,
        lens: LensProfile,
        settings: CameraSettings,
        toggles: EffectToggles,
        meteredEV100: Float,
        frameSeed: Float
    ) -> CGImage? {
        let width = scene.width
        let height = scene.height
        let count = width * height
        let seed = UInt32(max(0, frameSeed).rounded())
        let lensEnabled = toggles.lensEffects && toggles != .rawLinearOnly
        var opticalPixels = [SIMD3<Float>](repeating: .zero, count: count)
        var exposedPixels = [SIMD3<Float>](repeating: .zero, count: count)
        var bytes = [UInt8](repeating: 255, count: count * 4)

        for y in 0..<height {
            for x in 0..<width {
                let uv = SIMD2<Float>(
                    Float(x) / Float(max(1, width - 1)),
                    Float(y) / Float(max(1, height - 1))
                )
                var rgb = lensEnabled
                    ? sampleLensRGB(scene: scene, uv: uv, lens: lens, settings: settings, toggles: toggles)
                    : sampleScene(scene, uv: uv)

                if lensEnabled && toggles.vignetting {
                    let aspect = Float(width) / Float(height)
                    let centered = SIMD2<Float>((uv.x - 0.5) * aspect, uv.y - 0.5)
                    let radius = simd_length(centered) / max(0.0001, sqrt(aspect * aspect * 0.25 + 0.25))
                    rgb *= PipelineMath.vignetteFactor(
                        radiusNormalized: radius,
                        strength: lens.vignetteStrength,
                        power: lens.vignettePower,
                        aperture: settings.aperture,
                        maxAperture: lens.maxAperture
                    )
                }
                opticalPixels[y * width + x] = max(SIMD3<Float>(repeating: 0), rgb)
            }
        }

        if lensEnabled && toggles.flareAndBloom {
            let baseOpticalPixels = opticalPixels
            let ghostCount = max(0, min(8, lens.ghostCount))
            let center = SIMD2<Float>(repeating: 0.5)
            for y in 0..<height {
                for x in 0..<width {
                    let index = y * width + x
                    let uv = SIMD2<Float>(
                        Float(x) / Float(max(1, width - 1)),
                        Float(y) / Float(max(1, height - 1))
                    )
                    let texel = SIMD2<Float>(1 / Float(width), 1 / Float(height))
                    var bloomEnergy: Float = 0
                    for offset in [SIMD2<Float>(2, 0), SIMD2<Float>(-2, 0), SIMD2<Float>(0, 2), SIMD2<Float>(0, -2)] {
                        let sample = samplePixels(baseOpticalPixels, width: width, height: height, uv: uv + texel * offset)
                        bloomEnergy += max(0, PipelineMath.luminance(sample) - lens.bloomThreshold)
                    }
                    bloomEnergy = (bloomEnergy * 0.25) / (1 + bloomEnergy * 0.0625)
                    let baseRGB = baseOpticalPixels[index]
                    var lensRGB = baseRGB + SIMD3<Float>(repeating: bloomEnergy * lens.bloomStrength)

                    let centered = uv - center
                    var ghostEnergy: Float = 0
                    for ghost in 0..<ghostCount {
                        let scale = 0.25 + 0.18 * Float(ghost)
                        let ghostRGB = samplePixels(baseOpticalPixels, width: width, height: height, uv: center - centered * scale)
                        let excess = max(0, PipelineMath.luminance(ghostRGB) - lens.bloomThreshold)
                        ghostEnergy += excess / (1 + excess * 0.25)
                    }
                    lensRGB += lens.flareTintSIMD * (ghostEnergy * lens.flareIntensity * 0.035)
                    opticalPixels[index] = lensRGB * SIMD3<Float>(1 + lens.coatingWarmth, 1, 1 - lens.coatingWarmth)
                }
            }
        }

        if toggles.apertureEffects && toggles != .rawLinearOnly {
            if toggles.depthOfField {
                opticalPixels = applyDepthOfField(
                    scene: scene,
                    pixels: opticalPixels,
                    lens: lens,
                    settings: settings
                )
            }
            if toggles.starbursts {
                opticalPixels = applyStarbursts(
                    scene: scene,
                    pixels: opticalPixels,
                    lens: lens,
                    settings: settings
                )
            }
        }

        let delta = PipelineMath.exposureDeltaStops(selected: settings, meteredEV100: meteredEV100)
        let gain = PipelineMath.linearExposureGain(deltaStops: delta)
        for index in 0..<count {
            var rgb = opticalPixels[index]
            if toggles.filmExposure {
                rgb = PipelineMath.applyMatrix3x3(film.spectralMatrix, to: rgb * gain)
            }
            exposedPixels[index] = max(SIMD3<Float>(repeating: 0.0001), rgb)
        }

        let radius = max(1, Int((film.halation.radius * Float(min(width, height))).rounded()))
        let neighbors: [(Int, Int)] = [(-1, -1), (0, -1), (1, -1), (-1, 0), (1, 0), (-1, 1), (0, 1), (1, 1)]
        let curves = [film.curves.red, film.curves.green, film.curves.blue]
        let orangeMask = [film.orangeMaskSIMD.x, film.orangeMaskSIMD.y, film.orangeMaskSIMD.z]

        for y in 0..<height {
            for x in 0..<width {
                let index = y * width + x
                let p = index * 4
                var rgb = exposedPixels[index]

                if toggles.halation && film.halation.enabled {
                    var energy: Float = 0
                    for (dx, dy) in neighbors {
                        let sx = max(0, min(width - 1, x + dx * radius))
                        let sy = max(0, min(height - 1, y + dy * radius))
                        energy += PipelineMath.halationExcess(
                            linearLuminance: PipelineMath.luminance(exposedPixels[sy * width + sx]),
                            params: film.halation
                        )
                    }
                    rgb += film.halation.tintSIMD * (energy * 0.125 * film.halation.strength)
                }

                var density = rgb
                if toggles.filmResponse {
                    density = SIMD3<Float>(
                        PipelineMath.hdDensity(linearExposure: rgb.x, curve: curves[0], pushPullStops: settings.pushPullStops),
                        PipelineMath.hdDensity(linearExposure: rgb.y, curve: curves[1], pushPullStops: settings.pushPullStops),
                        PipelineMath.hdDensity(linearExposure: rgb.z, curve: curves[2], pushPullStops: settings.pushPullStops)
                    )
                    if toggles.crosstalk {
                        density = PipelineMath.applyMatrix3x3(film.crosstalkMatrix, to: density)
                    }
                    if toggles.grain {
                        let values = [density.x, density.y, density.z]
                        let gx = Int(Float(x) / max(0.2, film.grain.size))
                        let gy = Int(Float(y) / max(0.2, film.grain.size))
                        let common = PipelineMath.deterministicGrainNoise(x: gx, y: gy, seed: seed, channel: 0)
                        var grained = [Float](repeating: 0, count: 3)
                        for channel in 0..<3 {
                            let independent = film.isMonochrome ? common : PipelineMath.deterministicGrainNoise(
                                x: gx,
                                y: gy,
                                seed: seed,
                                channel: UInt32(channel + 1)
                            )
                            let noise = common * (1 - film.grain.colorVariation) + independent * film.grain.colorVariation
                            let curve = curves[channel]
                            let normalized = max(0, min(1, (values[channel] - curve.dMin) / max(0.1, curve.dMax - curve.dMin)))
                            let amplitude = PipelineMath.grainAmplitude(normalizedDensity: normalized, iso: Float(settings.iso), params: film.grain)
                            grained[channel] = max(curve.dMin, values[channel] + noise * amplitude)
                        }
                        density = SIMD3<Float>(grained[0], grained[1], grained[2])
                    }
                }

                var outLinear = rgb
                if toggles.developmentAndScan {
                    if toggles.filmResponse {
                        outLinear = SIMD3<Float>(
                            PipelineMath.scanDensityToLinear(density: density.x, curve: curves[0], type: film.type, orangeMaskComponent: orangeMask[0], scannerContrast: film.scannerContrast),
                            PipelineMath.scanDensityToLinear(density: density.y, curve: curves[1], type: film.type, orangeMaskComponent: orangeMask[1], scannerContrast: film.scannerContrast),
                            PipelineMath.scanDensityToLinear(density: density.z, curve: curves[2], type: film.type, orangeMaskComponent: orangeMask[2], scannerContrast: film.scannerContrast)
                        )
                    } else {
                        outLinear = max(SIMD3<Float>(repeating: 0), min(SIMD3<Float>(repeating: 1), rgb))
                    }
                    outLinear = max(SIMD3<Float>(repeating: 0), PipelineMath.applyMatrix3x3(film.scannerMatrix, to: outLinear))
                    outLinear *= SIMD3<Float>(1 + film.scannerWarmth * 0.45, 1, 1 - film.scannerWarmth * 0.45)
                    if film.isMonochrome {
                        outLinear = SIMD3<Float>(repeating: PipelineMath.luminance(outLinear))
                    }
                } else {
                    outLinear = rgb / (SIMD3<Float>(repeating: 1) + rgb)
                }

                bytes[p] = UInt8(max(0, min(255, Int((PipelineMath.linearToSRGB(outLinear.x) * 255).rounded()))))
                bytes[p + 1] = UInt8(max(0, min(255, Int((PipelineMath.linearToSRGB(outLinear.y) * 255).rounded()))))
                bytes[p + 2] = UInt8(max(0, min(255, Int((PipelineMath.linearToSRGB(outLinear.z) * 255).rounded()))))
            }
        }
        return SyntheticSceneGenerator.makeCGImage(rgba8: bytes, width: width, height: height)
    }

    private func applyDepthOfField(
        scene: SyntheticLinearScene,
        pixels: [SIMD3<Float>],
        lens: LensProfile,
        settings: CameraSettings
    ) -> [SIMD3<Float>] {
        guard scene.depthMeters.count == scene.width * scene.height else { return pixels }
        let width = scene.width
        let height = scene.height
        var softened = pixels
        let focusMM = max(lens.minFocusDistanceM * 1_000, settings.focusDistanceMeters * 1_000)
        let focalMM = lens.focalLengthMM
        let aperture = max(1.0, settings.aperture)
        let sensorPixelsPerMM = Float(width) / 36.0
        let sampleCount = 8
        let bladeCount = max(3, lens.bladeCount)
        let polygonSector = 2 * Float.pi / Float(bladeCount)

        for y in 0..<height {
            for x in 0..<width {
                let index = y * width + x
                let depthMM = max(focalMM * 1.1, scene.depthMeters[index] * 1_000)
                let circleOfConfusionMM = focalMM * focalMM * abs(depthMM - focusMM)
                    / (aperture * max(1, focusMM - focalMM) * depthMM)
                let radiusPixels = min(12, circleOfConfusionMM * sensorPixelsPerMM)
                guard radiusPixels >= 0.75 else { continue }

                let uv = SIMD2<Float>(
                    Float(x) / Float(max(1, width - 1)),
                    Float(y) / Float(max(1, height - 1))
                )
                var bokeh = SIMD3<Float>(repeating: 0)
                for sample in 0..<sampleCount {
                    let angle = (Float(sample) + 0.5) * (2 * Float.pi / Float(sampleCount))
                    let localAngle = (angle + polygonSector * 0.5).truncatingRemainder(dividingBy: polygonSector) - polygonSector * 0.5
                    let polygonRadius = cos(.pi / Float(bladeCount)) / max(0.25, cos(localAngle))
                    let offset = SIMD2<Float>(cos(angle), sin(angle)) * (radiusPixels * polygonRadius)
                    let sampleUV = uv + SIMD2<Float>(offset.x / Float(width), offset.y / Float(height))
                    bokeh += samplePixels(pixels, width: width, height: height, uv: sampleUV)
                }
                softened[index] = bokeh / Float(sampleCount)
            }
        }
        return softened
    }

    private func applyStarbursts(
        scene: SyntheticLinearScene,
        pixels: [SIMD3<Float>],
        lens: LensProfile,
        settings: CameraSettings
    ) -> [SIMD3<Float>] {
        let strength = PipelineMath.starburstStrength(aperture: settings.aperture)
        guard strength > 0 else { return pixels }

        let bladeCount = max(5, lens.bladeCount)
        let spikeCount = PipelineMath.starburstSpikeCount(bladeCount: bladeCount)
        let lineCount = min(spikeCount / 2, 4)
        let threshold = max(0.25, lens.bloomThreshold * 0.35)
        let distances: [Float] = [4, 10, 16, 22, 28, 34]
        var streaked = pixels

        for y in 0..<scene.height {
            for x in 0..<scene.width {
                let index = y * scene.width + x
                let uv = SIMD2<Float>(
                    Float(x) / Float(max(1, scene.width - 1)),
                    Float(y) / Float(max(1, scene.height - 1))
                )
                var streakColor = SIMD3<Float>(repeating: 0)

                for line in 0..<lineCount {
                    let angle = Float.pi * Float(line) / Float(lineCount) + Float.pi / (2 * Float(bladeCount))
                    let direction = SIMD2<Float>(cos(angle), sin(angle))
                    for distance in distances {
                        for side: Float in [-1, 1] {
                            let sampleUV = uv + direction * (distance * side)
                                / SIMD2<Float>(Float(scene.width), Float(scene.height))
                            let sample = sampleScene(scene, uv: sampleUV)
                            let luminance = PipelineMath.luminance(sample)
                            let excess = max(0, luminance - threshold)
                            streakColor += sample * (excess / max(0.001, luminance))
                                / (1 + distance * 0.045)
                        }
                    }
                }
                streaked[index] += streakColor * (strength * 0.25)
            }
        }
        return streaked
    }

    private func sampleScene(_ scene: SyntheticLinearScene, uv: SIMD2<Float>) -> SIMD3<Float> {
        let x = max(0, min(Float(scene.width - 1), uv.x * Float(max(0, scene.width - 1))))
        let y = max(0, min(Float(scene.height - 1), uv.y * Float(max(0, scene.height - 1))))
        let x0 = Int(x)
        let y0 = Int(y)
        let x1 = min(scene.width - 1, x0 + 1)
        let y1 = min(scene.height - 1, y0 + 1)
        let fx = x - Float(x0)
        let fy = y - Float(y0)
        func pixel(_ px: Int, _ py: Int) -> SIMD3<Float> {
            let offset = (py * scene.width + px) * 4
            return SIMD3<Float>(scene.rgbaFloat32[offset], scene.rgbaFloat32[offset + 1], scene.rgbaFloat32[offset + 2])
        }
        let top = pixel(x0, y0) * (1 - fx) + pixel(x1, y0) * fx
        let bottom = pixel(x0, y1) * (1 - fx) + pixel(x1, y1) * fx
        return top * (1 - fy) + bottom * fy
    }

    private func samplePixels(_ pixels: [SIMD3<Float>], width: Int, height: Int, uv: SIMD2<Float>) -> SIMD3<Float> {
        let x = max(0, min(Float(width - 1), uv.x * Float(max(0, width - 1))))
        let y = max(0, min(Float(height - 1), uv.y * Float(max(0, height - 1))))
        let x0 = Int(x)
        let y0 = Int(y)
        let x1 = min(width - 1, x0 + 1)
        let y1 = min(height - 1, y0 + 1)
        let fx = x - Float(x0)
        let fy = y - Float(y0)
        let top = pixels[y0 * width + x0] * (1 - fx) + pixels[y0 * width + x1] * fx
        let bottom = pixels[y1 * width + x0] * (1 - fx) + pixels[y1 * width + x1] * fx
        return top * (1 - fy) + bottom * fy
    }

    private func sampleLensRGB(
        scene: SyntheticLinearScene,
        uv: SIMD2<Float>,
        lens: LensProfile,
        settings: CameraSettings,
        toggles: EffectToggles
    ) -> SIMD3<Float> {
        let aspect = Float(scene.width) / Float(scene.height)
        let focalScale = min(1, 35.0 / max(35.0, lens.focalLengthMM))
        let centered = SIMD2<Float>((uv.x - 0.5) * aspect, uv.y - 0.5) * focalScale
        let r2 = simd_dot(centered, centered)
        let distort = toggles.distortion ? PipelineMath.distortionScale(r2: r2, k1: lens.distortionK1, k2: lens.distortionK2) : 1
        let mappedUV = SIMD2<Float>(0.5 + centered.x * distort / aspect, 0.5 + centered.y * distort)
        var rgb = sampleScene(scene, uv: mappedUV)

        if toggles.chromaticAberration {
            let ca = lens.chromaticAberration * r2
            let mappedCenter = SIMD2<Float>(0.5, 0.5)
            let offset = mappedUV - mappedCenter
            let redUV = mappedCenter + offset * (1 + ca)
            let blueUV = mappedCenter + offset * (1 - ca)
            rgb.x = sampleScene(scene, uv: redUV).x
            rgb.z = sampleScene(scene, uv: blueUV).z
        }

        if toggles.cornerSoftness {
            let radius = simd_length(centered)
            let wideOpen = lens.maxAperture / max(lens.maxAperture, settings.aperture)
            let blur = max(0, min(0.28, radius * lens.cornerSoftness * (0.35 + 0.65 * wideOpen)))
            let texel = SIMD2<Float>(1 / Float(scene.width), 1 / Float(scene.height))
            let neighbors = sampleScene(scene, uv: mappedUV + SIMD2<Float>(texel.x, 0))
                + sampleScene(scene, uv: mappedUV - SIMD2<Float>(texel.x, 0))
                + sampleScene(scene, uv: mappedUV + SIMD2<Float>(0, texel.y))
                + sampleScene(scene, uv: mappedUV - SIMD2<Float>(0, texel.y))
            rgb = rgb * (1 - blur) + neighbors * (0.25 * blur)
        }
        return max(SIMD3<Float>(repeating: 0), rgb)
    }
}
