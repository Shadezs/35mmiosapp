import Foundation
import simd

nonisolated struct CameraBody: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let subtitle: String
    let bodyStyle: String
    let accentHex: String
    let surfaceHex: String
    let maxShutter: Int
    let minShutterSeconds: Double
    let viewfinderCoverage: Double
    let defaultLensId: String
    let hasCoupledMeter: Bool
    let shutterSignature: String
}

nonisolated struct LensProfile: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let focalLengthMM: Float
    let maxAperture: Float
    let minAperture: Float
    let minFocusDistanceM: Float
    let bladeCount: Int
    let distortionK1: Float
    let distortionK2: Float
    let cornerSoftness: Float
    let vignetteStrength: Float
    let vignettePower: Float
    let chromaticAberration: Float
    let flareIntensity: Float
    let flareTint: [Float]
    let ghostCount: Int
    let bloomStrength: Float
    let bloomThreshold: Float
    let coatingWarmth: Float
    let characterNote: String

    var flareTintSIMD: SIMD3<Float> {
        SIMD3<Float>(
            flareTint.indices.contains(0) ? flareTint[0] : 1,
            flareTint.indices.contains(1) ? flareTint[1] : 0.8,
            flareTint.indices.contains(2) ? flareTint[2] : 0.6
        )
    }
}

nonisolated enum FilmType: String, Codable, Sendable {
    case negative
    case slide
}

nonisolated struct ChannelCurve: Codable, Hashable, Sendable {
    let dMin: Float
    let dMax: Float
    let gamma: Float
    let toe: Float
    let shoulder: Float
    let exposureOffset: Float
}

nonisolated struct FilmCurves: Codable, Hashable, Sendable {
    let red: ChannelCurve
    let green: ChannelCurve
    let blue: ChannelCurve
}

nonisolated struct HalationParams: Codable, Hashable, Sendable {
    let enabled: Bool
    let strength: Float
    let threshold: Float
    let radius: Float
    let tint: [Float]

    var tintSIMD: SIMD3<Float> {
        SIMD3<Float>(
            tint.indices.contains(0) ? tint[0] : 1.0,
            tint.indices.contains(1) ? tint[1] : 0.3,
            tint.indices.contains(2) ? tint[2] : 0.08
        )
    }
}

nonisolated struct ReciprocityParams: Codable, Hashable, Sendable {
    let criticalSeconds: Float
    let exponent: Float
    let colorShift: [Float]

    var colorShiftSIMD: SIMD3<Float> {
        SIMD3<Float>(
            colorShift.indices.contains(0) ? colorShift[0] : 0,
            colorShift.indices.contains(1) ? colorShift[1] : 0,
            colorShift.indices.contains(2) ? colorShift[2] : 0
        )
    }
}

nonisolated struct GrainParams: Codable, Hashable, Sendable {
    let baseAmount: Float
    let size: Float
    let colorVariation: Float
    let densityPeak: Float
    let densityWidth: Float
}

nonisolated struct FilmStock: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let code: String
    let subtitle: String
    let process: String
    let type: FilmType
    let baseISO: Int
    let accentHex: String
    let isMonochrome: Bool
    let whiteBalanceKelvin: Float
    let spectralMatrix: [Float]
    let halation: HalationParams
    let curves: FilmCurves
    let orangeMask: [Float]
    let crosstalkMatrix: [Float]
    let reciprocity: ReciprocityParams
    let grain: GrainParams
    let scannerMatrix: [Float]
    let scannerContrast: Float
    let scannerWarmth: Float
    let notes: String

    var orangeMaskSIMD: SIMD3<Float> {
        SIMD3<Float>(
            orangeMask.indices.contains(0) ? orangeMask[0] : 0,
            orangeMask.indices.contains(1) ? orangeMask[1] : 0,
            orangeMask.indices.contains(2) ? orangeMask[2] : 0
        )
    }
}

nonisolated struct GearCatalog: Sendable {
    let cameras: [CameraBody]
    let lenses: [LensProfile]
    let films: [FilmStock]

    static let shared: GearCatalog = GearCatalog.loadFromBundle()

    static func loadFromBundle(bundle: Bundle = .main) -> GearCatalog {
        let cameras: [CameraBody] = decodeJSON("cameras", in: bundle)
        let lenses: [LensProfile] = decodeJSON("lenses", in: bundle)
        let films: [FilmStock] = decodeJSON("films", in: bundle)
        return GearCatalog(cameras: cameras, lenses: lenses, films: films)
    }

    private static func decodeJSON<T: Decodable>(_ name: String, in bundle: Bundle) -> [T] {
        guard let url = bundle.url(forResource: name, withExtension: "json") else {
            assertionFailure("Missing \(name).json in bundle")
            return []
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode([T].self, from: data)
        } catch {
            assertionFailure("Failed to decode \(name).json: \(error)")
            return []
        }
    }

    func camera(id: String) -> CameraBody {
        cameras.first { $0.id == id } ?? cameras[0]
    }

    func lens(id: String) -> LensProfile {
        lenses.first { $0.id == id } ?? lenses[0]
    }

    func film(id: String) -> FilmStock {
        films.first { $0.id == id } ?? films[0]
    }
}
