import Foundation
import simd

/// Pure, deterministic math for the Halide Roll linear-light film pipeline.
/// All formulas mirror `FilmPipeline.metal` so unit tests directly verify GPU behavior.
nonisolated enum PipelineMath {

    // MARK: - Transfer Functions (sRGB <-> Linear)

    static func srgbToLinear(_ c: Float) -> Float {
        let x = max(0.0, c)
        if x <= 0.04045 {
            return x / 12.92
        }
        return pow((x + 0.055) / 1.055, 2.4)
    }

    static func linearToSRGB(_ c: Float) -> Float {
        let x = max(0.0, min(1.0, c))
        if x <= 0.0031308 {
            return x * 12.92
        }
        return 1.055 * pow(x, 1.0 / 2.4) - 0.055
    }

    static func luminance(_ rgb: SIMD3<Float>) -> Float {
        0.2126 * rgb.x + 0.7152 * rgb.y + 0.0722 * rgb.z
    }

    // MARK: - Exposure & Light Metering

    /// Camera EV100 for given aperture (f-number), shutter duration (seconds), and ISO.
    /// EV100 = log2(N^2 / t) - log2(ISO / 100)
    static func ev100(aperture: Float, shutterSeconds: Float, iso: Float) -> Float {
        let safeN = max(0.5, aperture)
        let safeT = max(1.0 / 16000.0, shutterSeconds)
        let safeISO = max(12.5, iso)
        return log2((safeN * safeN) / safeT) - log2(safeISO / 100.0)
    }

    /// Stops offset relative to the metered exposure EV100.
    /// Positive = overexposed (more light hit film than metered), negative = underexposed.
    static func exposureDeltaStops(
        selected: CameraSettings,
        meteredEV100: Float
    ) -> Float {
        let chosenEV = ev100(
            aperture: selected.aperture,
            shutterSeconds: selected.shutterSeconds,
            iso: Float(selected.iso)
        )
        return meteredEV100 - chosenEV
    }

    /// Linear multiplier to convert a neutral metered linear scene into the selected exposure.
    static func linearExposureGain(deltaStops: Float) -> Float {
        let clamped = max(-8.0, min(8.0, deltaStops))
        return pow(2.0, clamped)
    }

    /// Recommended shutter speed (seconds) to hit `meteredEV100` for the given aperture and ISO.
    static func recommendedShutterSeconds(
        aperture: Float,
        iso: Float,
        meteredEV100: Float
    ) -> Float {
        let safeN = max(0.5, aperture)
        let safeISO = max(12.5, iso)
        let evAtISO = meteredEV100 + log2(safeISO / 100.0)
        return (safeN * safeN) / max(0.0001, pow(2.0, evAtISO))
    }

    /// EV100 estimate from an average linear scene luminance (18% middle gray = 0.18).
    /// Assumes calibration constant K = 12.5 cd·s/m^2.
    static func meterEV100FromLinearScene(meanLuminance: Float, baseSceneEV100: Float = 10.0) -> Float {
        let safeL = max(0.0005, meanLuminance)
        return baseSceneEV100 + log2(safeL / 0.18)
    }

    // MARK: - Schwarzschild Reciprocity Failure

    /// Effective exposure time and stop loss due to reciprocity failure at long exposures.
    static func reciprocityEffectiveSeconds(
        meteredSeconds: Float,
        params: ReciprocityParams
    ) -> Float {
        guard meteredSeconds > params.criticalSeconds, params.exponent > 1.0 else {
            return meteredSeconds
        }
        let ratio = meteredSeconds / max(0.01, params.criticalSeconds)
        return params.criticalSeconds * pow(ratio, params.exponent)
    }

    /// Exposure loss in stops when shooting at `shutterSeconds` without compensating.
    /// Negative or zero (0 = no loss).
    static func reciprocityStopLoss(
        shutterSeconds: Float,
        params: ReciprocityParams
    ) -> Float {
        guard shutterSeconds > params.criticalSeconds, params.exponent > 1.0 else {
            return 0.0
        }
        // If actual time T only delivers effective exposure equivalent to T^(1/p) * Tc^(1 - 1/p)
        let p = params.exponent
        let ratio = shutterSeconds / max(0.01, params.criticalSeconds)
        let effectiveDelivered = params.criticalSeconds * pow(ratio, 1.0 / p)
        return log2(max(0.0001, effectiveDelivered) / shutterSeconds)
    }

    static func reciprocityColorShift(
        shutterSeconds: Float,
        params: ReciprocityParams
    ) -> SIMD3<Float> {
        guard shutterSeconds > params.criticalSeconds else {
            return .zero
        }
        let stopsPast = log2(shutterSeconds / max(0.01, params.criticalSeconds))
        return params.colorShiftSIMD * min(3.0, stopsPast)
    }

    // MARK: - Color Matrices

    static func applyMatrix3x3(_ m: [Float], to v: SIMD3<Float>) -> SIMD3<Float> {
        guard m.count == 9 else { return v }
        return SIMD3<Float>(
            m[0] * v.x + m[1] * v.y + m[2] * v.z,
            m[3] * v.x + m[4] * v.y + m[5] * v.z,
            m[6] * v.x + m[7] * v.y + m[8] * v.z
        )
    }

    // MARK: - H&D Characteristic Film Curve

    /// Evaluates the Hurter–Driffield density curve for a linear exposure value `E`
    /// where `E = 0.18` is nominal middle gray.
    /// Returns film optical density in `[dMin, dMax]`.
    static func hdDensity(
        linearExposure: Float,
        curve: ChannelCurve,
        pushPullStops: Float = 0.0
    ) -> Float {
        let safeE = max(1e-5, linearExposure)
        // Log10 exposure centered on middle gray (0.18).
        let logH = log10(safeE / 0.18) + curve.exposureOffset * 0.30103 + pushPullStops * 0.30103
        // Effective contrast increases mildly with push, softens with pull.
        let effectiveGamma = max(0.25, curve.gamma * (1.0 + pushPullStops * 0.09))
        let span = max(0.1, curve.dMax - curve.dMin)

        // Smooth S-curve in log-exposure space using shifted logistic/tanh approximation
        // parameterized by gamma at the midtone inflection and toe/shoulder softness.
        let scaled = (logH * effectiveGamma * 2.15) / span
        let toeShape = max(0.12, curve.toe)
        let shoulderShape = max(0.12, curve.shoulder)

        let asym: Float
        if scaled < 0 {
            let k = 1.0 / (0.65 + toeShape)
            asym = scaled * k
        } else {
            let k = 1.0 / (0.65 + shoulderShape)
            asym = scaled * k
        }

        // Logistic mapped to [0, 1], with 0 -> ~0.46 so shadows preserve headroom on negative.
        let midShift: Float = -0.15
        let t = 1.0 / (1.0 + exp(-(asym + midShift) * 2.2))
        return curve.dMin + span * t
    }

    /// Maps film optical density back into normalized linear display signal (0...1).
    /// Negatives invert density (higher exposure -> denser negative -> brighter print/scan).
    /// Slides are positive transparencies (higher exposure -> lower density -> brighter light).
    static func scanDensityToLinear(
        density: Float,
        curve: ChannelCurve,
        type: FilmType,
        orangeMaskComponent: Float = 0.0,
        scannerContrast: Float = 1.0
    ) -> Float {
        let span = max(0.1, curve.dMax - curve.dMin)
        let normalizedDensity: Float
        switch type {
        case .negative:
            // Remove base fog + orange mask before inverting
            let cleanD = density - curve.dMin - orangeMaskComponent * 0.25
            let inv = max(0.0, min(1.0, (cleanD / span)))
            normalizedDensity = inv
        case .slide:
            // Reversal: dense = dark, clear = bright
            let t = 1.0 - max(0.0, min(1.0, (density - curve.dMin) / span))
            normalizedDensity = t
        }

        // Scanner tone curve: gentle S-curve centered around 0.45 in log/gamma space
        let centered = normalizedDensity - 0.45
        let contrasted = max(0.0, min(1.0, 0.45 + centered * scannerContrast))
        // Convert scan perceptual tone to linear light
        return pow(contrasted, 2.2)
    }

    // MARK: - Grain & Halation Math

    /// Silver halide grain RMS amplitude as a function of film density and ISO.
    /// Peaks near `densityPeak` (midtones/upper shadows) and increases with sqrt(ISO/100).
    static func grainAmplitude(
        normalizedDensity: Float,
        iso: Float,
        params: GrainParams
    ) -> Float {
        let isoScale = pow(max(50.0, iso) / 400.0, 0.42)
        let d = normalizedDensity - params.densityPeak
        let w = max(0.08, params.densityWidth)
        let densityEnvelope = exp(-(d * d) / (2.0 * w * w))
        return params.baseAmount * isoScale * (0.28 + 0.72 * densityEnvelope)
    }

    /// Deterministic, zero-centered noise shared by the CPU renderer and Metal shader.
    static func deterministicGrainNoise(x: Int, y: Int, seed: UInt32, channel: UInt32) -> Float {
        var value = UInt32(truncatingIfNeeded: x) &* 374_761_393
        value = value &+ (UInt32(truncatingIfNeeded: y) &* 668_265_263)
        value = value &+ (seed &* 2_246_822_519)
        value = value &+ (channel &* 3_266_489_917)
        value = (value ^ (value >> 13)) &* 1_274_126_177
        value ^= value >> 16
        return Float(value & 0x00ff_ffff) * (2.0 / 16_777_215.0) - 1.0
    }

    /// Halation excess light above film-base reflection threshold.
    static func halationExcess(
        linearLuminance: Float,
        params: HalationParams
    ) -> Float {
        guard params.enabled else { return 0.0 }
        let excess = max(0.0, linearLuminance - params.threshold)
        // Soft knee so very bright lights don't blow out numerically
        return excess / (1.0 + excess * 0.25)
    }

    // MARK: - Lens Optical Math

    /// Brown–Conrady radial distortion factor.
    /// `r2` is squared normalized radius from optical center.
    static func distortionScale(r2: Float, k1: Float, k2: Float) -> Float {
        1.0 + k1 * r2 + k2 * r2 * r2
    }

    /// Physical cos^4 + mechanical barrel vignetting attenuation in [0, 1].
    static func vignetteFactor(
        radiusNormalized: Float,
        strength: Float,
        power: Float,
        aperture: Float,
        maxAperture: Float
    ) -> Float {
        // Stopping down reduces optical vignetting significantly.
        let stopRatio = max(0.0, min(1.0, maxAperture / max(maxAperture, aperture)))
        let effectiveStrength = strength * (0.35 + 0.65 * stopRatio)
        let r = max(0.0, min(1.5, radiusNormalized))
        let falloff = pow(r, max(1.0, power))
        return max(0.08, 1.0 - effectiveStrength * min(1.2, falloff))
    }

    /// Lateral chromatic aberration radial scale factor for red/green/blue.
    static func lateralCAScales(amount: Float) -> SIMD3<Float> {
        SIMD3<Float>(1.0 + amount, 1.0, 1.0 - amount)
    }

    // MARK: - Aperture, DoF & Starbursts

    /// Thin-lens circle-of-confusion radius (normalized fraction of image height)
    /// for a given pixel depth and focus distance.
    static func circleOfConfusion(
        pixelDepthMeters: Float,
        focusDistanceMeters: Float,
        focalLengthMM: Float,
        aperture: Float
    ) -> Float {
        let z = max(0.15, pixelDepthMeters)
        let s = max(0.15, focusDistanceMeters)
        let f = focalLengthMM * 0.001 // meters
        let n = max(1.0, aperture)
        let sensorHeight: Float = 0.024 // 35mm full-frame height = 24mm
        let cocMeters = abs(z - s) / max(z, 0.05) * (f * f) / max(0.001, n * max(0.05, s - f))
        return max(0.0, min(0.045, cocMeters / sensorHeight))
    }

    /// Signed distance check approximation for an N-bladed regular polygon aperture.
    static func polygonApertureWeight(offset: SIMD2<Float>, bladeCount: Int, radius: Float) -> Float {
        let n = Float(max(5, bladeCount))
        let r = simd_length(offset)
        if radius <= 0.0001 { return r < 0.0001 ? 1.0 : 0.0 }
        let angle = atan2(offset.y, offset.x)
        let sector = (2.0 * Float.pi) / n
        let local = abs((angle.truncatingRemainder(dividingBy: sector) + sector).truncatingRemainder(dividingBy: sector) - sector * 0.5)
        let polyR = radius * cos(Float.pi / n) / max(0.15, cos(local))
        return r <= polyR ? 1.0 : 0.0
    }

    /// Diffraction starburst intensity at a stopped-down aperture (peaks f/8–f/16).
    static func starburstStrength(aperture: Float) -> Float {
        let t = max(0.0, min(1.0, (aperture - 4.0) / 12.0))
        return t * t
    }

    /// Number of diffraction spikes produced by `bladeCount` aperture blades.
    /// Even blade counts produce N spikes; odd blade counts produce 2N spikes.
    static func starburstSpikeCount(bladeCount: Int) -> Int {
        let b = max(5, bladeCount)
        return (b % 2 == 0) ? b : b * 2
    }
}
