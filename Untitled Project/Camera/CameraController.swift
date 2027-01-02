import Foundation
import AVFoundation
import CoreImage
import CoreMotion
import ImageIO
import Combine
#if canImport(UIKit)
import UIKit
#endif

/// Result of a single shutter release before film development.
nonisolated struct RawCapturePayload: Sendable {
    let imageData: Data?
    let isBayerRAW: Bool
    let linearRGBA16Data: Data?
    let depthMap: LinearDepthMap?
    let width: Int
    let height: Int
    let sceneMeanLuminance: Float
    let meteredEV100: Float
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
    var isManualFocusSupported = false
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
    @ObservationIgnored private let depthOutput = AVCaptureDepthDataOutput()
    @ObservationIgnored private var depthSynchronizer: AVCaptureDataOutputSynchronizer?
    @ObservationIgnored private let videoQueue = DispatchQueue(label: "com.halideroll.camera.video")
    @ObservationIgnored private nonisolated(unsafe) let previewCIContext = CIContext()
    @ObservationIgnored private nonisolated(unsafe) var lastPreviewFrameTime: TimeInterval = 0
    @ObservationIgnored private nonisolated(unsafe) var lastMeterUpdateTime: TimeInterval = 0
    @ObservationIgnored private var videoDevice: AVCaptureDevice?
    @ObservationIgnored private nonisolated(unsafe) weak var meteringDevice: AVCaptureDevice?
    private var activeContinuation: CheckedContinuation<RawCapturePayload?, Never>?
    private var pendingRawData: Data?
    private var pendingDepthData: LinearDepthMap?
    private var pendingProcessedData: Data?
    private var pendingMeteredEV100: Float = 9.8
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

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            } else if device.isExposureModeSupported(.autoExpose) {
                device.exposureMode = .autoExpose
            } else {
                NSLog("Halide Roll camera does not support automatic exposure.")
            }
        } catch {
            NSLog("Halide Roll could not enable automatic camera exposure: %@", String(describing: error))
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
        let rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        let portraitAngle = rotationCoordinator.videoRotationAngleRelative(toDeviceOrientation: .portrait)
        let canAddVideoOutput = session.canAddOutput(videoOutput)
        if canAddVideoOutput {
            session.addOutput(videoOutput)
            if let connection = videoOutput.connection(with: .video),
               connection.isVideoRotationAngleSupported(portraitAngle) {
                connection.videoRotationAngle = portraitAngle
            }
        }

        if canAddVideoOutput, session.canAddOutput(depthOutput) {
            depthOutput.alwaysDiscardsLateDepthData = true
            session.addOutput(depthOutput)
            if let connection = depthOutput.connection(with: .depthData),
               connection.isVideoRotationAngleSupported(portraitAngle) {
                connection.videoRotationAngle = portraitAngle
            }
            let synchronizer = AVCaptureDataOutputSynchronizer(dataOutputs: [videoOutput, depthOutput])
            synchronizer.setDelegate(self, queue: videoQueue)
            depthSynchronizer = synchronizer
        } else if canAddVideoOutput {
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        }

        session.commitConfiguration()
        isConfigured = true

        let hasRaw = !photoOutput.availableRawPhotoPixelFormatTypes.isEmpty
        let hasDepth = photoOutput.isDepthDataDeliverySupported
        let supportsManualFocus = device.isLockingFocusWithCustomLensPositionSupported
        let adjustableAperture = device.activeFormat.minLensAperture < device.activeFormat.maxLensAperture

        Task { @MainActor in
            self.isRAWAvailable = hasRaw
            self.isDepthAvailable = hasDepth
            self.isManualFocusSupported = supportsManualFocus
            self.isHardwareApertureAdjustable = adjustableAperture
            if hasRaw {
                self.statusMessage = hasDepth ? "Bayer RAW + Depth" : "Bayer RAW"
            } else {
                self.statusMessage = "Linear Processed Fallback"
            }
        }
    }

    /// Applies manual focus to hardware; shutter, aperture, and ISO remain simulated in the film pipeline.
    func applyHardwareSettings(_ settings: CameraSettings, lens: LensProfile) {
        guard !isSimulator, let device = videoDevice else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }

                if settings.manualFocusEnabled && device.isLockingFocusWithCustomLensPositionSupported {
                    let position = settings.normalizedFocusPosition(minDistance: lens.minFocusDistanceM)
                    device.setFocusModeLocked(lensPosition: position)
                } else if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
            } catch {
                NSLog("Halide Roll could not apply camera focus settings: %@", String(describing: error))
                Task { @MainActor [weak self] in
                    self?.statusMessage = "Could not apply camera focus settings"
                }
            }
        }
    }

    func resetToAutoExposure() {
        guard !isSimulator, let device = videoDevice else { return }
        sessionQueue.async {
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
            } catch {
                NSLog("Halide Roll could not restore automatic camera exposure: %@", String(describing: error))
            }
        }
    }

    nonisolated private static func readMeterEV100(from device: AVCaptureDevice) -> Float? {
        let shutterSeconds = Float(CMTimeGetSeconds(device.exposureDuration))
        let iso = device.iso
        guard shutterSeconds > 0, iso > 0 else { return nil }
        return PipelineMath.ev100(
            aperture: device.lensAperture,
            shutterSeconds: shutterSeconds,
            iso: iso
        )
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
                guard let device = self.videoDevice,
                      let meteredEV100 = Self.readMeterEV100(from: device) else {
                    continuation.resume(returning: nil)
                    return
                }
                self.pendingRawData = nil
                self.pendingDepthData = nil
                self.pendingProcessedData = nil
                self.pendingMeteredEV100 = meteredEV100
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
        let orientationValue = (photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1
        let imageOrientation = CGImagePropertyOrientation(rawValue: orientationValue) ?? .up
        let orientedDepthData = photo.depthData?.applyingExifOrientation(imageOrientation)
        let depthMap = extractDepthMap(from: orientedDepthData)

        Task { @MainActor in
            if isRaw {
                self.pendingRawData = data
            } else {
                self.pendingProcessedData = data
            }
            if let depthMap {
                self.pendingDepthData = depthMap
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
                imageData: self.pendingRawData ?? self.pendingProcessedData,
                isBayerRAW: self.pendingRawData != nil,
                linearRGBA16Data: nil,
                depthMap: self.pendingDepthData,
                width: Int(resolvedSettings.photoDimensions.width),
                height: Int(resolvedSettings.photoDimensions.height),
                sceneMeanLuminance: 0.18,
                meteredEV100: self.pendingMeteredEV100,
                usedSyntheticFallback: false,
                capturedAt: Date(),
                motionVector: .zero
            )
            continuation?.resume(returning: payload)
        }
    }

    nonisolated private func extractDepthMap(from depthData: AVDepthData?) -> LinearDepthMap? {
        guard let depth = depthData?.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32) else {
            return nil
        }
        let buffer = depth.depthDataMap
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }

        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, height > 0, bytesPerRow >= width * MemoryLayout<Float>.size else { return nil }

        var depthMeters = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float.self)
            for x in 0..<width {
                let value = row[x]
                depthMeters[y * width + x] = value.isFinite && value > 0 ? value : 0
            }
        }
        return LinearDepthMap(width: width, height: height, depthMeters: depthMeters)
    }
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureDataOutputSynchronizerDelegate {
    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        processVideoFrame(from: pixelBuffer, depthData: nil)
    }

    nonisolated func dataOutputSynchronizer(
        _ synchronizer: AVCaptureDataOutputSynchronizer,
        didOutput synchronizedDataCollection: AVCaptureSynchronizedDataCollection
    ) {
        guard let videoData = synchronizedDataCollection.synchronizedData(for: videoOutput) as? AVCaptureSynchronizedSampleBufferData,
              !videoData.sampleBufferWasDropped,
              let pixelBuffer = CMSampleBufferGetImageBuffer(videoData.sampleBuffer) else { return }

        let synchronizedDepth = synchronizedDataCollection.synchronizedData(for: depthOutput) as? AVCaptureSynchronizedDepthData
        let depthData = synchronizedDepth.flatMap { $0.depthDataWasDropped ? nil : $0.depthData }
        processVideoFrame(from: pixelBuffer, depthData: depthData)
    }

    nonisolated private func processVideoFrame(from pixelBuffer: CVPixelBuffer, depthData: AVDepthData?) {
        let now = Date.timeIntervalSinceReferenceDate
        var previewScene: SyntheticLinearScene?
        if now - lastPreviewFrameTime >= 1.0 / 24.0 {
            lastPreviewFrameTime = now
            previewScene = makeLinearPreviewScene(from: pixelBuffer, depthData: depthData)
        }

        var meterEV100: Float?
        if now - lastMeterUpdateTime >= 0.25 {
            lastMeterUpdateTime = now
            if let device = meteringDevice {
                meterEV100 = Self.readMeterEV100(from: device)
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

    nonisolated private func makeLinearPreviewScene(
        from pixelBuffer: CVPixelBuffer,
        depthData: AVDepthData?
    ) -> SyntheticLinearScene? {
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
        let scene = SyntheticLinearScene(
            width: width,
            height: height,
            rgbaFloat32: pixels,
            depthMeters: []
        )
        return scene.replacingDepthMap(extractDepthMap(from: depthData), fallbackMeters: 2.0)
    }
}
