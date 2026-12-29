import AVFoundation
import SwiftUI
import UIKit

struct ContentView: View {
    private let catalog = GearCatalog.shared
    @State private var pipeline = MetalFilmPipeline()
    @State private var camera = CameraController()
    @State private var selectedCameraID = "vektor-m1"
    @State private var selectedLensID = "luminar-35"
    @State private var selectedFilmID = "solis-400"
    @State private var rollLength = RollLength.twentyFour
    @State private var settings = CameraSettings()
    @State private var roll = FilmRoll(length: .twentyFour, filmID: "solis-400")
    @State private var simulatorScene = SyntheticSceneGenerator.makeTestScene(width: 480, height: 320)
    @State private var simulatorPreviewImage: CGImage?
    @State private var previewRenderer = FilmPreviewRenderer()
    @State private var isCapturing = false
    @State private var isDeveloping = false
    @State private var captureError: LocalizedStringResource?

    private var selectedCamera: CameraBody { catalog.camera(id: selectedCameraID) }
    private var selectedLens: LensProfile { catalog.lens(id: selectedLensID) }
    private var gearIsLocked: Bool { roll.hasStarted || roll.isDeveloped }

    var body: some View {
        ZStack {
            Color(red: 0.07, green: 0.07, blue: 0.065).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    CameraHeaderView(status: camera.statusMessage)

                    CameraViewfinderSection(
                        session: camera.session,
                        isSimulator: camera.isSimulator,
                        processedImage: previewRenderer.image,
                        simulatorImage: simulatorPreviewImage,
                        viewfinderCoverage: selectedCamera.viewfinderCoverage
                    )

                    GearSelectionSection(
                        cameras: catalog.cameras,
                        lenses: catalog.lenses,
                        films: catalog.films,
                        selectedCameraID: $selectedCameraID,
                        selectedLensID: $selectedLensID,
                        selectedFilmID: $selectedFilmID,
                        isLocked: gearIsLocked,
                        onCameraChanged: { camera in
                            selectedLensID = camera.defaultLensId
                            settings.clamp(to: catalog.lens(id: selectedLensID))
                        }
                    )

                    ExposureControlSection(settings: $settings, lens: selectedLens, meteredEV100: camera.meteredEV100)

                    FilmTransportSection(
                        length: $rollLength,
                        frameCount: roll.frameCount,
                        remainingFrames: roll.remainingFrames,
                        isFull: roll.isFull,
                        isDeveloped: roll.isDeveloped,
                        isCapturing: isCapturing,
                        isDeveloping: isDeveloping,
                        canChangeLength: !gearIsLocked,
                        captureAction: { Task { await captureFrame() } },
                        developAction: developRoll,
                        newRollAction: startNewRoll
                    )

                    if let captureError {
                        Text(captureError)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if let developedFrames = roll.developedFrames {
                        FilmGallerySection(frames: developedFrames)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
        }
        .preferredColorScheme(.dark)
        .task {
            simulatorPreviewImage = SyntheticSceneGenerator.makeSRGBPreviewImage(from: simulatorScene)
            await camera.requestAndStart()
            camera.applyHardwareSettings(settings, lens: selectedLens)
            refreshPreview()
        }
        .onDisappear { camera.stop() }
        .onChange(of: settings) { _, newSettings in
            camera.applyHardwareSettings(newSettings, lens: selectedLens)
            refreshPreview()
        }
        .onChange(of: selectedCameraID) { _, _ in
            refreshPreview()
        }
        .onChange(of: selectedFilmID) { _, filmID in
            guard !gearIsLocked else { return }
            roll = FilmRoll(length: rollLength, filmID: filmID)
            refreshPreview()
        }
        .onChange(of: selectedLensID) { _, lensID in
            settings.clamp(to: catalog.lens(id: lensID))
            refreshPreview()
        }
        .onChange(of: camera.previewFrameID) { _, _ in
            refreshPreview(scene: camera.latestPreviewScene)
        }
        .onChange(of: rollLength) { _, length in
            guard !gearIsLocked else { return }
            roll = FilmRoll(length: length, filmID: selectedFilmID)
        }
    }

    private func refreshPreview(scene: SyntheticLinearScene? = nil) {
        let liveScene = camera.isSimulator ? nil : (scene ?? camera.latestPreviewScene)
        let sourceScene = liveScene ?? simulatorScene
        previewRenderer.render(
            scene: sourceScene,
            film: catalog.film(id: selectedFilmID),
            lens: selectedLens,
            settings: settings,
            toggles: .allOn,
            meteredEV100: camera.meteredEV100,
            frameSeed: 17,
            motionVector: camera.latestMotionVector,
            sourceFrameID: camera.previewFrameID,
            hasLiveCameraFrame: liveScene != nil
        )
    }

    private func captureFrame() async {
        guard roll.canExpose, !isCapturing else { return }
        isCapturing = true
        captureError = nil
        defer { isCapturing = false }

        let scene: SyntheticLinearScene
        if camera.isSimulator {
            scene = simulatorScene
        } else {
            guard let payload = await camera.captureLatentFrame(),
                  let imageData = payload.rawDNGData,
                  let decodedScene = pipeline.decodeLinearScene(from: imageData, maxDimension: 640) else {
                captureError = "The photo could not be captured or decoded. Try again."
                return
            }
            scene = decodedScene
        }

        let frame = LatentFilmFrame(
            scene: scene,
            settings: settings,
            lens: selectedLens,
            meteredEV100: camera.meteredEV100
        )
        guard roll.append(frame) else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func developRoll() {
        guard roll.isFull, !roll.isDeveloped, !isDeveloping else { return }
        isDeveloping = true
        defer { isDeveloping = false }

        let film = catalog.film(id: roll.filmID)
        let succeeded = roll.develop { frame in
            pipeline.render(
                scene: frame.scene,
                film: film,
                lens: frame.lens,
                settings: frame.settings,
                toggles: .allOn,
                meteredEV100: frame.meteredEV100,
                frameSeed: frame.grainSeed
            )
        }
        if !succeeded {
            captureError = "The roll could not be developed. Your exposures are still safe."
        }
    }

    private func startNewRoll() {
        selectedFilmID = roll.filmID
        roll = FilmRoll(length: rollLength, filmID: selectedFilmID)
        captureError = nil
    }
}

private struct CameraHeaderView: View {
    let status: LocalizedStringResource

    var body: some View {
        VStack(spacing: 5) {
            Text("HALIDE ROLL")
                .font(.caption.monospaced().weight(.semibold))
                .tracking(3)
                .foregroundStyle(.secondary)
            Text(status)
                .font(.caption2.monospaced())
                .foregroundStyle(.white.opacity(0.65))
        }
        .frame(maxWidth: .infinity)
    }
}

private struct CameraViewfinderSection: View {
    let session: AVCaptureSession
    let isSimulator: Bool
    let processedImage: CGImage?
    let simulatorImage: CGImage?
    let viewfinderCoverage: Double

    var body: some View {
        ZStack {
            Color.black
            if let processedImage {
                Image(decorative: processedImage, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else if isSimulator, let simulatorImage {
                Image(decorative: simulatorImage, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else {
                CameraPreviewView(session: session)
            }
            ViewfinderGrid()
                .stroke(.white.opacity(0.25), lineWidth: 0.6)
                .padding(12)
                .accessibilityHidden(true)
            ViewfinderCoverageGuide(coverage: viewfinderCoverage)
                .stroke(.white.opacity(0.6), style: StrokeStyle(lineWidth: 0.8, dash: [5, 4]))
                .padding(12)
                .accessibilityHidden(true)
        }
        .aspectRatio(
            processedImage.map { CGFloat($0.width) / CGFloat($0.height) } ?? 3.0 / 2.0,
            contentMode: .fit
        )
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.18), lineWidth: 1))
        .accessibilityLabel("Camera viewfinder")
    }
}

private struct ViewfinderGrid: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for fraction in [1.0 / 3.0, 2.0 / 3.0] {
            path.move(to: CGPoint(x: rect.width * fraction, y: 0))
            path.addLine(to: CGPoint(x: rect.width * fraction, y: rect.height))
            path.move(to: CGPoint(x: 0, y: rect.height * fraction))
            path.addLine(to: CGPoint(x: rect.width, y: rect.height * fraction))
        }
        return path
    }
}

private struct ViewfinderCoverageGuide: Shape {
    let coverage: Double

    func path(in rect: CGRect) -> Path {
        let scale = CGFloat(min(1, max(0, coverage)))
        let size = CGSize(width: rect.width * scale, height: rect.height * scale)
        let origin = CGPoint(x: (rect.width - size.width) / 2, y: (rect.height - size.height) / 2)
        return Path(roundedRect: CGRect(origin: origin, size: size), cornerRadius: 2)
    }
}

private struct GearSelectionSection: View {
    let cameras: [CameraBody]
    let lenses: [LensProfile]
    let films: [FilmStock]
    @Binding var selectedCameraID: String
    @Binding var selectedLensID: String
    @Binding var selectedFilmID: String
    let isLocked: Bool
    let onCameraChanged: (CameraBody) -> Void

    private var selectedCamera: CameraBody { cameras.first { $0.id == selectedCameraID } ?? cameras[0] }
    private var selectedLens: LensProfile { lenses.first { $0.id == selectedLensID } ?? lenses[0] }
    private var selectedFilm: FilmStock { films.first { $0.id == selectedFilmID } ?? films[0] }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            SectionEyebrow(title: "LOAD YOUR CAMERA")
            HStack(spacing: 8) {
                Menu {
                    Picker("Camera", selection: $selectedCameraID) {
                        ForEach(cameras) { camera in
                            Text(camera.name).tag(camera.id)
                        }
                    }
                } label: {
                    GearValueControl(title: "BODY", value: selectedCamera.name)
                }
                .onChange(of: selectedCameraID) { _, cameraID in
                    if let camera = cameras.first(where: { $0.id == cameraID }) {
                        onCameraChanged(camera)
                    }
                }

                Menu {
                    Picker("Lens", selection: $selectedLensID) {
                        ForEach(lenses) { lens in
                            Text(lens.name).tag(lens.id)
                        }
                    }
                } label: {
                    GearValueControl(title: "LENS", value: selectedLens.name)
                }

                Menu {
                    Picker("Film Stock", selection: $selectedFilmID) {
                        ForEach(films) { film in
                            Text(film.name).tag(film.id)
                        }
                    }
                } label: {
                    GearValueControl(title: "FILM", value: selectedFilm.code)
                }
            }
            .disabled(isLocked)
            if isLocked {
                Text("Gear is locked after the first exposure. Develop this roll, then load a new one to change equipment.", comment: "Explanation shown when the camera, lens, and film selectors are disabled after a roll has started.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct ExposureControlSection: View {
    @Binding var settings: CameraSettings
    let lens: LensProfile
    let meteredEV100: Float

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                SectionEyebrow(title: "EXPOSURE")
                Spacer()
                Text("METER EV \(meteredEV100, format: .number.precision(.fractionLength(1)))")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.white.opacity(0.65))
            }
            HStack(spacing: 8) {
                Menu {
                    Picker("Aperture", selection: $settings.aperture) {
                        ForEach(ExposureScale.apertures.filter { $0 >= lens.maxAperture && $0 <= lens.minAperture }, id: \.self) { value in
                            Text(ExposureScale.formatAperture(value)).tag(value)
                        }
                    }
                } label: {
                    GearValueControl(title: "APERTURE", value: ExposureScale.formatAperture(settings.aperture))
                }

                Menu {
                    Picker("Shutter Speed", selection: $settings.shutterSeconds) {
                        ForEach(ExposureScale.shutterSeconds, id: \.self) { value in
                            Text(ExposureScale.formatShutter(value)).tag(value)
                        }
                    }
                } label: {
                    GearValueControl(title: "SHUTTER", value: ExposureScale.formatShutter(settings.shutterSeconds))
                }

                Menu {
                    Picker("ISO", selection: $settings.iso) {
                        ForEach(ExposureScale.isos, id: \.self) { value in
                            Text("ISO \(value)").tag(value)
                        }
                    }
                } label: {
                    GearValueControl(title: "SENSITIVITY", value: "ISO \(settings.iso)")
                }
            }
            Text("EV OFFSET \(PipelineMath.exposureDeltaStops(selected: settings, meteredEV100: meteredEV100), format: .number.sign(strategy: .always()).precision(.fractionLength(1)))")
                .font(.caption2.monospaced())
                .foregroundStyle(.white.opacity(0.55))
        }
    }
}

private struct FilmTransportSection: View {
    @Binding var length: RollLength
    let frameCount: Int
    let remainingFrames: Int
    let isFull: Bool
    let isDeveloped: Bool
    let isCapturing: Bool
    let isDeveloping: Bool
    let canChangeLength: Bool
    let captureAction: () -> Void
    let developAction: () -> Void
    let newRollAction: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                SectionEyebrow(title: "35MM ROLL")
                Spacer()
                Picker("Roll Length", selection: $length) {
                    Text("24 FRAMES").tag(RollLength.twentyFour)
                    Text("36 FRAMES").tag(RollLength.thirtySix)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 190)
                .disabled(!canChangeLength)
            }

            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("FRAME \(min(frameCount + 1, length.rawValue)) / \(length.rawValue)")
                        .font(.caption.monospaced().weight(.semibold))
                    Text("\(remainingFrames) exposures remaining")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: captureAction) {
                    ZStack {
                        Circle().fill(.white).frame(width: 62, height: 62)
                        Circle().strokeBorder(.black.opacity(0.75), lineWidth: 2).frame(width: 52, height: 52)
                        if isCapturing { ProgressView().tint(.black) }
                    }
                }
                .buttonStyle(.plain)
                .disabled(isCapturing || isFull || isDeveloped)
                .accessibilityLabel("Take photo")
            }

            if isFull && !isDeveloped {
                Button(action: developAction) {
                    Label(isDeveloping ? "DEVELOPING ROLL" : "DEVELOP ROLL", systemImage: "drop.fill")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.68, green: 0.35, blue: 0.17))
                .disabled(isDeveloping)
            } else if isDeveloped {
                Button("LOAD A NEW ROLL", action: newRollAction)
                    .frame(maxWidth: .infinity)
                    .buttonStyle(.bordered)
            } else {
                Text("Photos stay hidden until the roll is developed.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct FilmGallerySection: View {
    let frames: [DevelopedFilmFrame]
    private let columns = [GridItem(.adaptive(minimum: 130), spacing: 8)]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionEyebrow(title: "DEVELOPED NEGATIVES")
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(frames) { frame in
                    VStack(alignment: .leading, spacing: 5) {
                        Image(decorative: frame.image, scale: 1)
                            .resizable()
                            .aspectRatio(3.0 / 2.0, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                        Text("FRAME \(frame.frameNumber)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private struct GearValueControl: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(.caption2, design: .monospaced).weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(value)
                .font(.system(.caption, design: .monospaced).weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 10)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
        .contentShape(RoundedRectangle(cornerRadius: 7))
    }
}

private struct SectionEyebrow: View {
    let title: LocalizedStringResource

    var body: some View {
        Text(title)
            .font(.caption.monospaced().weight(.semibold))
            .tracking(1.2)
            .foregroundStyle(.white.opacity(0.65))
    }
}

#Preview {
    ContentView()
}
private struct TimedPreviewScene: Sendable {
    let scene: SyntheticLinearScene
    let timestamp: TimeInterval
}

private struct FilmPreviewRequest: Sendable {
    let scene: SyntheticLinearScene
    let temporalScenes: [SyntheticLinearScene]
    let film: FilmStock
    let lens: LensProfile
    let settings: CameraSettings
    let toggles: EffectToggles
    let meteredEV100: Float
    let frameSeed: Float
    let motionVector: SIMD2<Float>
}

@MainActor
@Observable
private final class FilmPreviewRenderer {
    @ObservationIgnored private let pipeline = MetalFilmPipeline()
    @ObservationIgnored private var isRendering = false
    @ObservationIgnored private var pendingRequest: FilmPreviewRequest?
    @ObservationIgnored private var recentPreviewScenes: [TimedPreviewScene] = []
    @ObservationIgnored private var lastStoredFrameID: UInt64?
    @ObservationIgnored private var lastStoredFrameTime: TimeInterval = 0
    private(set) var image: CGImage?

    func render(
        scene: SyntheticLinearScene,
        film: FilmStock,
        lens: LensProfile,
        settings: CameraSettings,
        toggles: EffectToggles,
        meteredEV100: Float,
        frameSeed: Float,
        motionVector: SIMD2<Float>,
        sourceFrameID: UInt64,
        hasLiveCameraFrame: Bool
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        if hasLiveCameraFrame {
            if lastStoredFrameID != sourceFrameID, now - lastStoredFrameTime >= 0.1 {
                let historyScene = SyntheticLinearScene(
                    width: scene.width,
                    height: scene.height,
                    rgbaFloat32: scene.rgbaFloat32,
                    depthMeters: []
                )
                recentPreviewScenes.append(TimedPreviewScene(scene: historyScene, timestamp: now))
                recentPreviewScenes.removeAll { now - $0.timestamp > 1.0 }
                if recentPreviewScenes.count > 10 {
                    recentPreviewScenes.removeFirst(recentPreviewScenes.count - 10)
                }
                lastStoredFrameID = sourceFrameID
                lastStoredFrameTime = now
            }
        } else {
            recentPreviewScenes.removeAll(keepingCapacity: true)
            lastStoredFrameID = nil
            lastStoredFrameTime = 0
        }

        let eligibleHistory = hasLiveCameraFrame && settings.shutterSeconds >= 0.1
            ? recentPreviewScenes.filter {
                let age = now - $0.timestamp
                return age >= 0 && age <= Double(settings.shutterSeconds)
            }
            : []
        let historyLimit = min(5, max(1, Int(ceil(Double(settings.shutterSeconds) / 0.1))))
        let temporalScenes: [SyntheticLinearScene]
        if eligibleHistory.count <= historyLimit {
            temporalScenes = eligibleHistory.map(\.scene)
        } else if historyLimit == 1 {
            temporalScenes = eligibleHistory.suffix(1).map(\.scene)
        } else {
            temporalScenes = (0..<historyLimit).map { index in
                let sourceIndex = index * (eligibleHistory.count - 1) / (historyLimit - 1)
                return eligibleHistory[sourceIndex].scene
            }
        }

        pendingRequest = FilmPreviewRequest(
            scene: scene,
            temporalScenes: temporalScenes,
            film: film,
            lens: lens,
            settings: settings,
            toggles: toggles,
            meteredEV100: meteredEV100,
            frameSeed: frameSeed,
            motionVector: motionVector
        )
        renderPendingRequest()
    }

    private func renderPendingRequest() {
        guard !isRendering, let request = pendingRequest else { return }
        pendingRequest = nil
        isRendering = true
        let pipeline = pipeline
        Task.detached(priority: .userInitiated) { [weak self] in
            let renderedImage = pipeline.render(
                scene: request.scene,
                film: request.film,
                lens: request.lens,
                settings: request.settings,
                toggles: request.toggles,
                meteredEV100: request.meteredEV100,
                frameSeed: request.frameSeed,
                motionVector: request.motionVector,
                temporalScenes: request.temporalScenes
            )
            await self?.finishRendering(renderedImage)
        }
    }

    private func finishRendering(_ renderedImage: CGImage?) {
        if pendingRequest == nil {
            image = renderedImage
        }
        isRendering = false
        renderPendingRequest()
    }
}

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> CameraPreviewContainer {
        let view = CameraPreviewContainer()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: CameraPreviewContainer, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
    }
}

final class CameraPreviewContainer: UIView {
    let previewLayer = AVCaptureVideoPreviewLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.addSublayer(previewLayer)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        layer.addSublayer(previewLayer)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        previewLayer.frame = bounds
    }
}

