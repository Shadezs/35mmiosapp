import CoreGraphics
import Foundation

nonisolated enum ExposureScale {
    static let apertures: [Float] = [1.4, 2.0, 2.8, 4.0, 5.6, 8.0, 11.0, 16.0]
    static let shutterSeconds: [Float] = [
        1.0, 1.0/2.0, 1.0/4.0, 1.0/8.0, 1.0/15.0,
        1.0/30.0, 1.0/60.0, 1.0/125.0, 1.0/250.0, 1.0/500.0, 1.0/1000.0
    ]
    static let isos: [Int] = [50, 100, 200, 400, 800, 1600, 3200]

    static func formatAperture(_ fNumber: Float) -> String {
        if fNumber.truncatingRemainder(dividingBy: 1.0) == 0 {
            return String(format: "f/%.0f", fNumber)
        }
        return String(format: "f/%.1f", fNumber)
    }

    static func formatShutter(_ seconds: Float) -> String {
        if seconds >= 0.99 {
            return String(format: "%.0fs", seconds)
        }
        let denom = max(1, Int((1.0 / seconds).rounded()))
        return "1/\(denom)"
    }

    static func formatFocusDistance(_ meters: Float) -> String {
        if meters >= 10.0 {
            return "∞"
        }
        return String(format: "%.2fm", meters)
    }
}

nonisolated struct CameraSettings: Codable, Hashable, Sendable {
    var aperture: Float = 2.8
    var shutterSeconds: Float = 1.0 / 500.0
    var iso: Int = 400
    var focusDistanceMeters: Float = 2.0
    var manualFocusEnabled: Bool = false
    var pushPullStops: Float = 0.0

    mutating func clamp(to lens: LensProfile) {
        aperture = max(lens.maxAperture, min(lens.minAperture, aperture))
        focusDistanceMeters = max(lens.minFocusDistanceM, min(15.0, focusDistanceMeters))
    }

    /// Normalized lens position (0.0 closest ... 1.0 far/infinity) for AVFoundation & DoF.
    func normalizedFocusPosition(minDistance: Float) -> Float {
        let clamped = max(minDistance, min(15.0, focusDistanceMeters))
        let near = 1.0 / max(minDistance, 0.1)
        let far: Float = 1.0 / 15.0
        let current = 1.0 / clamped
        let t = (near - current) / max(near - far, Float(0.0001))
        return max(0.0, min(1.0, t))
    }
}

nonisolated struct EffectToggles: Codable, Hashable, Sendable {
    var lensEffects: Bool = true
    var distortion: Bool = true
    var cornerSoftness: Bool = true
    var vignetting: Bool = true
    var chromaticAberration: Bool = true
    var flareAndBloom: Bool = true
    var apertureEffects: Bool = true
    var depthOfField: Bool = true
    var starbursts: Bool = true
    var shutterEffects: Bool = true
    var motionBlur: Bool = true
    var filmExposure: Bool = true
    var halation: Bool = true
    var filmResponse: Bool = true
    var reciprocityFailure: Bool = true
    var crosstalk: Bool = true
    var grain: Bool = true
    var developmentAndScan: Bool = true

    static let allOn = EffectToggles()
    static let rawLinearOnly = EffectToggles(
        lensEffects: false,
        distortion: false,
        cornerSoftness: false,
        vignetting: false,
        chromaticAberration: false,
        flareAndBloom: false,
        apertureEffects: false,
        depthOfField: false,
        starbursts: false,
        shutterEffects: false,
        motionBlur: false,
        filmExposure: false,
        halation: false,
        filmResponse: false,
        reciprocityFailure: false,
        crosstalk: false,
        grain: false,
        developmentAndScan: false
    )
}
nonisolated enum RollLength: Int, CaseIterable, Identifiable, Codable, Sendable {
    case twentyFour = 24
    case thirtySix = 36

    var id: Int { rawValue }
}

nonisolated struct LatentFilmFrame: Identifiable, Sendable {
    let id: UUID
    let scene: SyntheticLinearScene
    let settings: CameraSettings
    let lens: LensProfile
    let meteredEV100: Float
    let grainSeed: Float

    init(
        id: UUID = UUID(),
        scene: SyntheticLinearScene,
        settings: CameraSettings,
        lens: LensProfile,
        meteredEV100: Float,
        grainSeed: Float = Float.random(in: 1...1_000_000)
    ) {
        self.id = id
        self.scene = scene
        self.settings = settings
        self.lens = lens
        self.meteredEV100 = meteredEV100
        self.grainSeed = grainSeed
    }
}

nonisolated struct DevelopedFilmFrame: Identifiable, Sendable {
    let id: UUID
    let image: CGImage
    let frameNumber: Int
    let fullResolutionFileURL: URL?

    init(id: UUID, image: CGImage, frameNumber: Int, fullResolutionFileURL: URL? = nil) {
        self.id = id
        self.image = image
        self.frameNumber = frameNumber
        self.fullResolutionFileURL = fullResolutionFileURL
    }
}

struct FilmRoll: Sendable {
    let length: RollLength
    let filmID: String
    private(set) var latentFrames: [LatentFilmFrame] = []
    private(set) var developedFrames: [DevelopedFilmFrame]?

    var frameCount: Int { latentFrames.count }
    var remainingFrames: Int { max(0, length.rawValue - frameCount) }
    var isFull: Bool { remainingFrames == 0 }
    var isDeveloped: Bool { developedFrames != nil }
    var hasStarted: Bool { frameCount > 0 }
    var canDevelop: Bool { hasStarted && !isDeveloped }
    var canExpose: Bool { !isFull && !isDeveloped }

    mutating func append(_ frame: LatentFilmFrame) -> Bool {
        guard canExpose else { return false }
        latentFrames.append(frame)
        return true
    }

    mutating func append(
        scene: SyntheticLinearScene,
        settings: CameraSettings,
        lens: LensProfile,
        meteredEV100: Float
    ) -> Bool {
        append(LatentFilmFrame(
            scene: scene,
            settings: settings,
            lens: lens,
            meteredEV100: meteredEV100
        ))
    }

    mutating func installDevelopedFrames(_ frames: [DevelopedFilmFrame]) -> Bool {
        guard canDevelop, frames.count == latentFrames.count else { return false }
        for (index, frame) in frames.enumerated() {
            guard frame.id == latentFrames[index].id, frame.frameNumber == index + 1 else { return false }
        }
        developedFrames = frames
        return true
    }

    mutating func develop(render: (LatentFilmFrame) -> CGImage?) -> Bool {
        guard canDevelop else { return false }

        var renderedFrames: [DevelopedFilmFrame] = []
        renderedFrames.reserveCapacity(latentFrames.count)
        for (index, frame) in latentFrames.enumerated() {
            guard let image = render(frame) else { return false }
            renderedFrames.append(DevelopedFilmFrame(id: frame.id, image: image, frameNumber: index + 1))
        }

        return installDevelopedFrames(renderedFrames)
    }
}

