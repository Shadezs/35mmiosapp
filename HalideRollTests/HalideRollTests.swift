import Testing
import CoreGraphics
import Foundation
import simd
@testable import MyApp

struct HalideRollTests {

    // MARK: - JSON Catalog Loading

    @Test func catalogLoadsAllGear() {
        let catalog = GearCatalog.loadFromBundle(bundle: Bundle(for: BundleAnchor.self))
        let mainCatalog = catalog.films.isEmpty ? GearCatalog.shared : catalog
        #expect(mainCatalog.cameras.count == 3)
        #expect(mainCatalog.lenses.count == 4)
        #expect(mainCatalog.films.count == 4)
        #expect(mainCatalog.films.contains { $0.type == .slide })
        #expect(mainCatalog.films.contains { $0.isMonochrome })
        #expect(mainCatalog.films.contains { $0.whiteBalanceKelvin == 3200 })
    }

    // MARK: - Exposure & Light Metering

    @Test func ev100MatchesSunny16Rule() {
        // Sunny 16: f/16, 1/100s, ISO 100 -> EV100 ~= 14.64
        let ev = PipelineMath.ev100(aperture: 16.0, shutterSeconds: 1.0 / 100.0, iso: 100.0)
        #expect(abs(ev - 14.643856) < 0.01)
    }

    @Test func exposureReciprocityEquivalentStops() {
        let evA = PipelineMath.ev100(aperture: 2.8, shutterSeconds: 1.0 / 250.0, iso: 400.0)
        let evB = PipelineMath.ev100(aperture: 4.0, shutterSeconds: 1.0 / 125.0, iso: 400.0)
        let evC = PipelineMath.ev100(aperture: 2.8, shutterSeconds: 1.0 / 500.0, iso: 800.0)
        #expect(abs(evA - evB) < 0.05)
        #expect(abs(evA - evC) < 0.05)
    }

    @Test func overAndUnderExposureShiftLinearGain() {
        let meter = PipelineMath.ev100(aperture: 4.0, shutterSeconds: 1.0 / 125.0, iso: 400.0)
        let normal = CameraSettings(aperture: 4.0, shutterSeconds: 1.0 / 125.0, iso: 400)
        let over1 = CameraSettings(aperture: 2.8, shutterSeconds: 1.0 / 125.0, iso: 400)
        let under2 = CameraSettings(aperture: 8.0, shutterSeconds: 1.0 / 125.0, iso: 400)

        let normalGain = PipelineMath.linearExposureGain(deltaStops: PipelineMath.exposureDeltaStops(selected: normal, meteredEV100: meter))
        let overGain = PipelineMath.linearExposureGain(deltaStops: PipelineMath.exposureDeltaStops(selected: over1, meteredEV100: meter))
        let underGain = PipelineMath.linearExposureGain(deltaStops: PipelineMath.exposureDeltaStops(selected: under2, meteredEV100: meter))

        #expect(abs(normalGain - 1.0) < 0.01)
        #expect(overGain > 1.9 && overGain < 2.15)
        #expect(underGain > 0.22 && underGain < 0.28)
    }

    // MARK: - Transfer Functions

    @Test func srgbLinearRoundTrip() {
        for v in [0.0, 0.02, 0.18, 0.5, 0.85, 1.0] as [Float] {
            let back = PipelineMath.linearToSRGB(PipelineMath.srgbToLinear(v))
            #expect(abs(back - v) < 0.001)
        }
    }

    // MARK: - H&D Characteristic Film Curve

    @Test func hdCurveIsMonotonicAndBounded() {
        let curve = ChannelCurve(dMin: 0.18, dMax: 2.15, gamma: 0.64, toe: 0.38, shoulder: 0.32, exposureOffset: 0.0)
        let exposures: [Float] = [0.001, 0.01, 0.05, 0.18, 0.5, 2.0, 8.0, 32.0]
        var prev = PipelineMath.hdDensity(linearExposure: exposures[0], curve: curve)
        #expect(prev >= curve.dMin && prev <= curve.dMax)
        for e in exposures.dropFirst() {
            let d = PipelineMath.hdDensity(linearExposure: e, curve: curve)
            #expect(d >= prev)
            #expect(d >= curve.dMin && d <= curve.dMax)
            prev = d
        }
    }

    @Test func pushDevelopmentIncreasesDensityAndMidtoneContrast() {
        let curve = ChannelCurve(dMin: 0.18, dMax: 2.15, gamma: 0.64, toe: 0.38, shoulder: 0.32, exposureOffset: 0.0)
        let normal = PipelineMath.hdDensity(linearExposure: 0.18, curve: curve, pushPullStops: 0.0)
        let pushed = PipelineMath.hdDensity(linearExposure: 0.18, curve: curve, pushPullStops: 2.0)
        let pulled = PipelineMath.hdDensity(linearExposure: 0.18, curve: curve, pushPullStops: -2.0)
        #expect(pushed > normal)
        #expect(normal > pulled)
    }

    @Test func filmScanRampIsMonotonicOnCPUAndGPU() throws {
        let bundledCatalog = GearCatalog.loadFromBundle(bundle: Bundle(for: BundleAnchor.self))
        let catalog = bundledCatalog.films.isEmpty ? GearCatalog.shared : bundledCatalog
        let films = catalog.films.isEmpty ? GearCatalog.shared.films : catalog.films
        try #require(!films.isEmpty, "The film catalog must load for the ramp test.")
        let lens = try #require(catalog.lenses.first ?? GearCatalog.shared.lenses.first)
        let pipeline = MetalFilmPipeline()

        let width = 256
        var pixels: [Float] = []
        pixels.reserveCapacity(width * 4)
        for index in 0..<width {
            let gray = Float(index) / Float(width - 1)
            pixels.append(contentsOf: [gray, gray, gray, 1.0])
        }
        let scene = SyntheticLinearScene(width: width, height: 1, rgbaFloat32: pixels, depthMeters: [])

        var toggles = EffectToggles.allOn
        toggles.lensEffects = false
        toggles.apertureEffects = false
        toggles.shutterEffects = false
        toggles.halation = false
        toggles.grain = false

        let settings = CameraSettings(aperture: 4.0, shutterSeconds: 1.0 / 125.0, iso: 400)
        let meteredEV100 = PipelineMath.ev100(
            aperture: settings.aperture,
            shutterSeconds: settings.shutterSeconds,
            iso: Float(settings.iso)
        )

        for film in films {
            let cpuImage = try #require(
                pipeline.renderCPUFallback(
                    scene: scene,
                    film: film,
                    lens: lens,
                    settings: settings,
                    toggles: toggles,
                    meteredEV100: meteredEV100,
                    frameSeed: 17
                )
            )
            let cpuFailure = firstMonotonicityFailure(in: cpuImage)
            #expect(cpuFailure == nil, "CPU \(film.id): \(cpuFailure ?? "no failure")")
        }

        guard pipeline.isMetalAvailable else {
            #expect(pipeline.isMetalAvailable, "GPU ramp checks require an available Metal device.")
            return
        }

        for film in films {
            let gpuImage = try #require(
                pipeline.render(
                    scene: scene,
                    film: film,
                    lens: lens,
                    settings: settings,
                    toggles: toggles,
                    meteredEV100: meteredEV100,
                    frameSeed: 17
                )
            )
            let gpuFailure = firstMonotonicityFailure(in: gpuImage)
            #expect(gpuFailure == nil, "GPU \(film.id): \(gpuFailure ?? "no failure")")
        }
    }

    @Test func slideAndNegativeScanDirection() {
        let curve = ChannelCurve(dMin: 0.10, dMax: 2.50, gamma: 1.0, toe: 0.25, shoulder: 0.25, exposureOffset: 0.0)
        let negDark = PipelineMath.scanDensityToLinear(density: 0.3, curve: curve, type: .negative)
        let negBright = PipelineMath.scanDensityToLinear(density: 2.2, curve: curve, type: .negative)
        #expect(negBright > negDark)

        let slideBright = PipelineMath.scanDensityToLinear(density: 0.3, curve: curve, type: .slide)
        let slideDark = PipelineMath.scanDensityToLinear(density: 2.2, curve: curve, type: .slide)
        #expect(slideBright > slideDark)
    }

    // MARK: - Reciprocity, Grain, Halation & Lens Math

    @Test func reciprocityFailureOnlyAppliesPastCriticalTime() {
        let rec = ReciprocityParams(criticalSeconds: 1.0, exponent: 1.25, colorShift: [0.02, -0.01, 0.04])
        #expect(PipelineMath.reciprocityStopLoss(shutterSeconds: 0.25, params: rec) == 0.0)
        #expect(PipelineMath.reciprocityStopLoss(shutterSeconds: 1.0, params: rec) == 0.0)
        let loss4s = PipelineMath.reciprocityStopLoss(shutterSeconds: 4.0, params: rec)
        #expect(loss4s < -0.3)
    }

    @Test func grainScalesWithISOAndPeaksNearMidtones() {
        let g = GrainParams(baseAmount: 0.04, size: 1.2, colorVariation: 0.3, densityPeak: 0.45, densityWidth: 0.35)
        let lowISO = PipelineMath.grainAmplitude(normalizedDensity: 0.45, iso: 100, params: g)
        let highISO = PipelineMath.grainAmplitude(normalizedDensity: 0.45, iso: 3200, params: g)
        let mid = PipelineMath.grainAmplitude(normalizedDensity: 0.45, iso: 400, params: g)
        let deepShadow = PipelineMath.grainAmplitude(normalizedDensity: 0.0, iso: 400, params: g)
        #expect(highISO > lowISO * 3.0)
        #expect(mid > deepShadow)
    }

    @Test func halationThresholdsBrightHighlights() {
        let h = HalationParams(enabled: true, strength: 0.5, threshold: 1.0, radius: 0.02, tint: [1, 0.25, 0.05])
        #expect(PipelineMath.halationExcess(linearLuminance: 0.5, params: h) == 0.0)
        #expect(PipelineMath.halationExcess(linearLuminance: 4.0, params: h) > 1.5)
    }

    @Test func lensVignetteDoFAndStarburstsBehavePhysically() {
        let vCenter = PipelineMath.vignetteFactor(radiusNormalized: 0.0, strength: 0.55, power: 3.0, aperture: 1.4, maxAperture: 1.4)
        let vCornerOpen = PipelineMath.vignetteFactor(radiusNormalized: 1.0, strength: 0.55, power: 3.0, aperture: 1.4, maxAperture: 1.4)
        let vCornerStopped = PipelineMath.vignetteFactor(radiusNormalized: 1.0, strength: 0.55, power: 3.0, aperture: 11.0, maxAperture: 1.4)
        #expect(vCenter == 1.0)
        #expect(vCornerOpen < vCornerStopped)

        let barrelScale = PipelineMath.distortionScale(r2: 1.0, k1: -0.055, k2: 0.014)
        let caScales = PipelineMath.lateralCAScales(amount: 0.004)
        #expect(barrelScale < 1.0)
        #expect(caScales.x > 1.0 && caScales.z < 1.0)

        let cocInFocus = PipelineMath.circleOfConfusion(pixelDepthMeters: 2.0, focusDistanceMeters: 2.0, focalLengthMM: 50, aperture: 1.4)
        let cocWide = PipelineMath.circleOfConfusion(pixelDepthMeters: 8.0, focusDistanceMeters: 2.0, focalLengthMM: 50, aperture: 1.4)
        let cocStopped = PipelineMath.circleOfConfusion(pixelDepthMeters: 8.0, focusDistanceMeters: 2.0, focalLengthMM: 50, aperture: 16.0)
        #expect(cocInFocus < 0.0001)
        #expect(cocWide > cocStopped * 5.0)

        #expect(PipelineMath.starburstSpikeCount(bladeCount: 6) == 6)
        #expect(PipelineMath.starburstSpikeCount(bladeCount: 7) == 14)
        #expect(PipelineMath.starburstStrength(aperture: 1.4) == 0.0)
        #expect(PipelineMath.starburstStrength(aperture: 16.0) == 1.0)
    }

    @Test func rollCanDevelopPartialOrFullAndThenLocks() throws {
        var roll = FilmRoll(length: .twentyFour, filmID: "solis-400")
        let renderedPixel = try #require(
            SyntheticSceneGenerator.makeCGImage(rgba8: [120, 90, 60, 255], width: 1, height: 1)
        )

        #expect(roll.remainingFrames == 24)
        #expect(!roll.canDevelop)
        #expect(!roll.develop { _ in renderedPixel })
        #expect(!roll.isDeveloped)

        let catalog = GearCatalog.shared
        let scene = SyntheticLinearScene(
            width: 1,
            height: 1,
            rgbaFloat32: [0.18, 0.18, 0.18, 1.0],
            depthMeters: [2.0]
        )
        let testLens = catalog.lens(id: "luminar-35")

        var partialRoll = FilmRoll(length: .twentyFour, filmID: "solis-400")
        #expect(partialRoll.append(
            scene: scene,
            settings: CameraSettings(),
            lens: testLens,
            meteredEV100: 9.8
        ))
        #expect(partialRoll.canDevelop)
        #expect(partialRoll.develop { _ in renderedPixel })
        #expect(partialRoll.developedFrames?.count == 1)
        #expect(!partialRoll.canExpose)

        for _ in 0..<24 {
            let appended = roll.append(
                scene: scene,
                settings: CameraSettings(),
                lens: testLens,
                meteredEV100: 9.8
            )
            #expect(appended)
        }
        #expect(roll.isFull)
        #expect(roll.frameCount == 24)
        let appendPastCapacity = roll.append(
            scene: scene,
            settings: CameraSettings(),
            lens: testLens,
            meteredEV100: 9.8
        )
        #expect(!appendPastCapacity)
        let failedDevelopment = roll.develop { _ in nil }
        #expect(!failedDevelopment)
        #expect(!roll.isDeveloped)

        let developmentSucceeded = roll.develop { _ in renderedPixel }
        #expect(developmentSucceeded)
        #expect(roll.isDeveloped)
        #expect(roll.developedFrames?.count == 24)
        let appendAfterDevelopment = roll.append(
            scene: scene,
            settings: CameraSettings(),
            lens: testLens,
            meteredEV100: 9.8
        )
        #expect(!appendAfterDevelopment)
    }
}


private func firstMonotonicityFailure(in image: CGImage) -> String? {
    guard let providerData = image.dataProvider?.data else {
        return "missing pixel data"
    }
    let data = providerData as Data
    let luminances = (0..<image.width).map { x -> Float in
        let offset = x * 4
        let red = PipelineMath.srgbToLinear(Float(data[offset]) / 255.0)
        let green = PipelineMath.srgbToLinear(Float(data[offset + 1]) / 255.0)
        let blue = PipelineMath.srgbToLinear(Float(data[offset + 2]) / 255.0)
        return 0.2126 * red + 0.7152 * green + 0.0722 * blue
    }

    for index in 1..<luminances.count where luminances[index] < luminances[index - 1] {
        return "input step \(index - 1)->\(index) decreased from \(luminances[index - 1]) to \(luminances[index])"
    }
    return nil
}

private final class BundleAnchor {}
