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
final class MetalFilmPipeline {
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
            self.library = try? dev.makeLibrary(source: FilmPipelineShaderSource.metalSource, options: opts)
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
        if let fn = library.makeFunction(name: "filmStage1Develop") {
            stage1Pipeline = try? device.makeComputePipelineState(function: fn)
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
        var linearCI: CIImage?
        if let rawFilter = CIRAWFilter(imageData: imageData, identifierHint: nil) {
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
            let native = rawFilter.nativeSize
            if max(native.width, native.height) > CGFloat(maxDimension) {
                rawFilter.scaleFactor = Float(CGFloat(maxDimension) / max(native.width, native.height))
            }
            linearCI = rawFilter.outputImage
        } else if let ci = CIImage(data: imageData) {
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

    func render(
        scene: SyntheticLinearScene,
        film: FilmStock,
        lens: LensProfile,
        settings: CameraSettings,
        toggles: EffectToggles,
        meteredEV100: Float,
        frameSeed: Float = 1.0,
        motionVector: SIMD2<Float> = .zero
    ) -> CGImage? {
        guard let device, let commandQueue, let pipeline = stage1Pipeline else {
            return renderCPUFallback(scene: scene, film: film, settings: settings, meteredEV100: meteredEV100)
        }

        let w = scene.width
        let h = scene.height
        let inDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: w, height: h, mipmapped: false)
        inDesc.usage = [.shaderRead]
        let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        outDesc.usage = [.shaderWrite]

        guard let inTex = device.makeTexture(descriptor: inDesc),
              let outTex = device.makeTexture(descriptor: outDesc) else {
            return nil
        }

        scene.rgbaFloat32.withUnsafeBytes { rawPtr in
            if let base = rawPtr.baseAddress {
                inTex.replace(
                    region: MTLRegionMake2D(0, 0, w, h),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: w * 4 * MemoryLayout<Float>.size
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

    private func renderCPUFallback(
        scene: SyntheticLinearScene,
        film: FilmStock,
        settings: CameraSettings,
        meteredEV100: Float
    ) -> CGImage? {
        let delta = PipelineMath.exposureDeltaStops(selected: settings, meteredEV100: meteredEV100)
        let gain = PipelineMath.linearExposureGain(deltaStops: delta)
        let count = scene.width * scene.height
        var bytes = [UInt8](repeating: 255, count: count * 4)
        for i in 0..<count {
            let p = i * 4
            var rgb = SIMD3<Float>(scene.rgbaFloat32[p], scene.rgbaFloat32[p + 1], scene.rgbaFloat32[p + 2]) * gain
            rgb = PipelineMath.applyMatrix3x3(film.spectralMatrix, to: rgb)
            let dR = PipelineMath.hdDensity(linearExposure: rgb.x, curve: film.curves.red, pushPullStops: settings.pushPullStops)
            let dG = PipelineMath.hdDensity(linearExposure: rgb.y, curve: film.curves.green, pushPullStops: settings.pushPullStops)
            let dB = PipelineMath.hdDensity(linearExposure: rgb.z, curve: film.curves.blue, pushPullStops: settings.pushPullStops)
            let sR = PipelineMath.scanDensityToLinear(density: dR, curve: film.curves.red, type: film.type, orangeMaskComponent: film.orangeMaskSIMD.x, scannerContrast: film.scannerContrast)
            let sG = PipelineMath.scanDensityToLinear(density: dG, curve: film.curves.green, type: film.type, orangeMaskComponent: film.orangeMaskSIMD.y, scannerContrast: film.scannerContrast)
            let sB = PipelineMath.scanDensityToLinear(density: dB, curve: film.curves.blue, type: film.type, orangeMaskComponent: film.orangeMaskSIMD.z, scannerContrast: film.scannerContrast)
            bytes[p] = UInt8(max(0, min(255, Int((PipelineMath.linearToSRGB(sR) * 255).rounded()))))
            bytes[p + 1] = UInt8(max(0, min(255, Int((PipelineMath.linearToSRGB(sG) * 255).rounded()))))
            bytes[p + 2] = UInt8(max(0, min(255, Int((PipelineMath.linearToSRGB(sB) * 255).rounded()))))
        }
        return SyntheticSceneGenerator.makeCGImage(rgba8: bytes, width: scene.width, height: scene.height)
    }
}
