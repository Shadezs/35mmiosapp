import Foundation
import AVFoundation
import CoreImage
import CoreMotion
import Combine
#if canImport(UIKit)
import UIKit
#endif

/// Result of a single shutter release before film development.
nonisolated struct RawCapturePayload: Sendable {
    let rawDNGData: Data?
    let linearRGBA16Data: Data?
    let depthData: Data?
    let width: Int
    let height: Int
    let sceneMeanLuminance: Float
    let usedSyntheticFallback: Bool
    let capturedAt: Date
    let motionVector: SIMD2<Float>
}

/// Manages AVFoundation camera capture with Bayer RAW & depth data when available,
/// plus graceful simulator / non-RAW fallback.
@Observable
final class CameraController: NSObject {
    let session = AVCaptureSession()
    var isRunning = false
    var isAuthorized = false
    var isRAWAvailable = false
    var isDepthAvailable = false
    var isHardwareApertureAdjustable = false
    var statusMessage: LocalizedStringResource = "Ready"
    var meteredEV100: Float = 9.8
    var previewFrameID: UInt64 = 0
    /// Estimated horizontal and vertical camera rotation rates in radians per second.
    var latestMotionVector: SIMD2<Float> = .zero
    @ObservationIgnored private(set) var latestPreviewScene: SyntheticLinearScene?

    @ObservationIgnored private let motionManager = CMMotionManager()
    @ObservationIgnored private let sessionQueue = DispatchQueue(label: "com.halideroll.camera.session")
    @ObservationIgnored private let photoOutput = AVCapturePhotoOutput()
    @ObservationIgnored private let videoOutput = AVCaptureVideoDataOutput()
    @ObservationIgnored private let videoQueue = DispatchQueue(label: "com.halideroll.camera.video")
    @ObservationIgnored private nonisolated(unsafe) let previewCIContext = CIContext()
    @ObservationIgnored private nonisolated(unsafe) var lastPreviewFrameTime: TimeInterval = 0
    @ObservationIgnored private nonisolated(unsafe) var lastMeterUpdateTime: TimeInterval = 0
    @ObservationIgnored private var videoDevice: AVCaptureDevice?
    @ObservationIgnored private nonisolated(unsafe) weak var meteringDevice: AVCaptureDevice?
    private var activeContinuation: CheckedContinuation<RawCapturePayload?, Never>?
    private var pendingRawData: Data?
    private var pendingDepthData: Data?
    private var pendingProcessedData: Data?
    private var isConfigured = false

    #if targetEnvironment(simulator)
    let isSimulator = true
    #else
    let isSimulator = false
    #endif

    override init() {
        super.init()
    }

    func requestAndStart() async {
        if isSimulator {
            statusMessage = "Simulator · Synthetic Linear HDR Scene"
            return
        }

        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        switch auth {
        case .authorized:
            isAuthorized = true
        case .notDetermined:
            isAuthorized = await AVCaptureDevice.requestAccess(for: .video)
        default:
            isAuthorized = false
            statusMessage = "Camera access denied in Settings"
            return
        }

        guard isAuthorized else { return }

        await withCheckedContinuation { continuation in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                self.configureSessionIfNeeded()
                if !self.session.isRunning {
                    self.session.startRunning()
                }
                Task { @MainActor in
                    self.isRunning = self.session.isRunning
                    self.startMotionUpdates()
                    continuation.resume()
                }
            }
        }
    }

    func stop() {
        motionManager.stopDeviceMotionUpdates()
        latestMotionVector = .zero
        guard !isSimulator else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            Task { @MainActor in
                self.isRunning = false
            }
        }
    }

    private func startMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable, !motionManager.isDeviceMotionActive else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 60.0
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, error in
            if let error {
                NSLog("Device motion updates failed: %@", error.localizedDescription)
                return
            }
            guard let rate = motion?.rotationRate else { return }
            self?.latestMotionVector = SIMD2<Float>(Float(rate.y), Float(-rate.x))
        }
    }

    private func configureSessionIfNeeded() {
        guard !isConfigured else { return }
        session.beginConfiguration()
        session.sessionPreset = .photo

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            Task { @MainActor in
                self.statusMessage = "No rear camera available"
            }
            return
        }

        session.addInput(input)
        videoDevice = device
        meteringDevice = device

        if session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoOutput.maxPhotoQualityPrioritization = .speed
            if photoOutput.isDepthDataDeliverySupported {
                photoOutput.isDepthDataDeliveryEnabled = true
            }
        }

        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
            if let connection = videoOutput.connection(with: .video) {
                let rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
                let portraitAngle = rotationCoordinator.videoRotationAngleRelative(toDeviceOrientation: .portrait)
                if connection.isVideoRotationAngleSupported(portraitAngle) {
                    connection.videoRotationAngle = portraitAngle
                }
            }
        }

        session.commitConfiguration()
        isConfigured = true

        let hasRaw = !photoOutput.availableRawPhotoPixelFormatTypes.isEmpty
        let hasDepth = photoOutput.isDepthDataDeliverySupported
        let adjustableAperture = device.activeFormat.minLensAperture < device.activeFormat.maxLensAperture

        Task { @MainActor in
            self.isRAWAvailable = hasRaw
            self.isDepthAvailable = hasDepth
            self.isHardwareApertureAdjustable = adjustableAperture
            if hasRaw {
                self.statusMessage = hasDepth ? "Bayer RAW + Depth" : "Bayer RAW"
            } else {
                self.statusMessage = "Linear Processed Fallback"
            }
        }
    }

    /// Applies manual exposure and focus settings to hardware when supported.
    /// Note: on fixed-aperture iPhones, aperture EV delta is simulated in linear Metal pipeline.
    func applyHardwareSettings(_ settings: CameraSettings, lens: LensProfile) {
        guard !isSimulator, let device = videoDevice else { return }
        sessionQueue.async {
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }

                // Exposure duration & ISO
                let format = device.activeFormat
                let minSec = CMTimeGetSeconds(format.minExposureDuration)
                let maxSec = CMTimeGetSeconds(format.maxExposureDuration)
                let clampedSec = max(minSec, min(maxSec, Double(settings.shutterSeconds)))
                let duration = CMTimeMakeWithSeconds(clampedSec, preferredTimescale: 1_000_000)
                let clampedISO = max(format.minISO, min(format.maxISO, Float(settings.iso)))

                if format.minLensAperture < format.maxLensAperture {
                    let clampedAperture = max(format.minLensAperture, min(format.maxLensAperture, settings.aperture))
                    if format.supportsExposureModeCustom(
                        lensAperture: clampedAperture,
                        duration: duration,
                        iso: clampedISO
                    ) {
                        device.setExposureModeCustom(lensAperture: clampedAperture, duration: duration, iso: clampedISO)
                    } else {
                        device.setExposureModeCustom(duration: duration, iso: clampedISO)
                    }
                } else {
                    device.setExposureModeCustom(duration: duration, iso: clampedISO)
                }

                // Focus
                if settings.manualFocusEnabled && device.isLockingFocusWithCustomLensPositionSupported {
                    let pos = settings.normalizedFocusPosition(minDistance: lens.minFocusDistanceM)
                    device.setFocusModeLocked(lensPosition: pos)
                } else if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
            } catch {
                // Keep UI responsive; software exposure pipeline still models the exact EV delta.
            }
        }
    }

    func resetToAutoExposure() {
        guard !isSimulator, let device = videoDevice else { return }
        sessionQueue.async {
            try? device.lockForConfiguration()
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            device.unlockForConfiguration()
        }
    }

    /// Captures a single latent frame (Bayer RAW DNG + Depth when supported, else nil for fallback).
    func captureLatentFrame(motionVector: SIMD2<Float> = .zero) async -> RawCapturePayload? {
        if isSimulator || !session.isRunning {
            return nil
        }

        return await withCheckedContinuation { continuation in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                self.pendingRawData = nil
                self.pendingDepthData = nil
                self.pendingProcessedData = nil
                self.activeContinuation = continuation

                let settings: AVCapturePhotoSettings
                if let rawFormat = self.photoOutput.availableRawPhotoPixelFormatTypes.first {
                    settings = AVCapturePhotoSettings(
                        rawPixelFormatType: rawFormat,
                        processedFormat: [AVVideoCodecKey: AVVideoCodecType.hevc]
                    )
                    settings.isAutoStillImageStabilizationEnabled = false
                } else {
                    settings = AVCapturePhotoSettings()
                }
                settings.photoQualityPrioritization = .speed
                if self.photoOutput.isDepthDataDeliveryEnabled {
                    settings.isDepthDataDeliveryEnabled = true
                    settings.embedsDepthDataInPhoto = true
                }
                self.photoOutput.capturePhoto(with: settings, delegate: self)
            }
        }
    }
}

extension CameraController: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        guard error == nil, let data = photo.fileDataRepresentation() else { return }
        let isRaw = photo.isRawPhoto
        let depthMapData = extractNormalizedDepthData(from: photo.depthData)

        Task { @MainActor in
            if isRaw {
                self.pendingRawData = data
            } else {
                self.pendingProcessedData = data
            }
            if let depthMapData {
                self.pendingDepthData = depthMapData
            }
        }
    }

    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        Task { @MainActor in
            let continuation = self.activeContinuation
            self.activeContinuation = nil
            guard error == nil else {
                continuation?.resume(returning: nil)
                return
            }
            let payload = RawCapturePayload(
                rawDNGData: self.pendingRawData ?? self.pendingProcessedData,
                linearRGBA16Data: nil,
                depthData: self.pendingDepthData,
                width: Int(resolvedSettings.photoDimensions.width),
                height: Int(resolvedSettings.photoDimensions.height),
                sceneMeanLuminance: 0.18,
                usedSyntheticFallback: false,
                capturedAt: Date(),
                motionVector: .zero
            )
            continuation?.resume(returning: payload)
        }
    }

    nonisolated private func extractNormalizedDepthData(from depthData: AVDepthData?) -> Data? {
        guard let depth = depthData?.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32) else {
            return nil
        }
        let buffer = depth.depthDataMap
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        return Data(bytes: base, count: bytesPerRow * height)
    }
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let now = Date.timeIntervalSinceReferenceDate
        var previewScene: SyntheticLinearScene?
        if now - lastPreviewFrameTime >= 1.0 / 24.0 {
            lastPreviewFrameTime = now
            if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                previewScene = makeLinearPreviewScene(from: pixelBuffer)
            }
        }

        var meterEV100: Float?
        if now - lastMeterUpdateTime >= 0.25 {
            lastMeterUpdateTime = now
            if let device = meteringDevice {
                let shutter = Float(CMTimeGetSeconds(device.exposureDuration))
                let aperture = device.lensAperture
                let iso = device.iso
                if shutter > 0, iso > 0 {
                    meterEV100 = PipelineMath.ev100(aperture: aperture, shutterSeconds: shutter, iso: iso)
                }
            }
        }

        guard previewScene != nil || meterEV100 != nil else { return }
        Task { @MainActor in
            if let previewScene {
                self.latestPreviewScene = previewScene
                self.previewFrameID &+= 1
            }
            if let meterEV100 {
                self.meteredEV100 = self.meteredEV100 * 0.85 + meterEV100 * 0.15
            }
        }
    }

    nonisolated private func makeLinearPreviewScene(from pixelBuffer: CVPixelBuffer) -> SyntheticLinearScene? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = image.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }

        let maxDimension: CGFloat = 480
        let scale = maxDimension / max(extent.width, extent.height)
        let width = max(1, Int((extent.width * scale).rounded()))
        let height = max(1, Int((extent.height * scale).rounded()))
        let translated = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let scaled = translated.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) ?? CGColorSpaceCreateDeviceRGB()
        var pixels = [Float](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            previewCIContext.render(
                scaled,
                toBitmap: baseAddress,
                rowBytes: width * 4 * MemoryLayout<Float>.size,
                bounds: bounds,
                format: .RGBAf,
                colorSpace: colorSpace
            )
        }
        return SyntheticLinearScene(
            width: width,
            height: height,
            rgbaFloat32: pixels,
            depthMeters: [Float](repeating: 2.0, count: width * height)
        )
    }
}
