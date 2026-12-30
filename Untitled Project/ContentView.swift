import AVFoundation
import Photos
import SwiftUI
import UIKit

struct ContentView: View {
    private let catalog = GearCatalog.shared
    @State private var pipeline = MetalFilmPipeline()
    @State private var camera = CameraController()
    @State private var cameraSounds = CameraSoundPlayer()
    @State private var selectedCameraID = "vektor-m1"
    @State private var selectedLensID = "luminar-35"
    @State private var selectedFilmID = "solis-400"
    @State private var rollLength = RollLength.twentyFour
    @State private var settings = CameraSettings()
    @State private var effectToggles = EffectToggles.allOn
    @State private var activeSheet: CameraSheet?
    @State private var developmentProgress = 0.0
    @State private var savedFrameIDs: Set<UUID> = []
    @State private var isSavingToPhotos = false
    @State private var photoSaveMessage: LocalizedStringResource?
    @State private var roll = FilmRoll(length: .twentyFour, filmID: "solis-400")
    @State private var simulatorScene = SyntheticSceneGenerator.makeTestScene(width: 480, height: 320)
    @State private var simulatorPreviewImage: CGImage?
    @State private var previewRenderer = FilmPreviewRenderer()
    @State private var isCapturing = false
    @State private var isWinding = false
    @State private var isDeveloping = false
    @State private var captureError: LocalizedStringResource?

    private enum CameraSheet: String, Identifiable {
        case debugLab
        case darkroom

        var id: String { rawValue }
    }

    private enum PhotoLibrarySaveError: Error {
        case changeNotApplied
    }

    private var selectedCamera: CameraBody { catalog.camera(id: selectedCameraID) }
    private var selectedLens: LensProfile { catalog.lens(id: selectedLensID) }
    private var gearIsLocked: Bool { roll.hasStarted || roll.isDeveloped }

    var body: some View {
        ZStack {
            Color(red: 0.07, green: 0.07, blue: 0.065).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    CameraHeaderView(status: camera.statusMessage) {
                        activeSheet = .debugLab
                    }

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

                    ExposureControlSection(
                        settings: $settings,
                        lens: selectedLens,
                        meteredEV100: camera.meteredEV100,
                        supportsManualFocus: camera.isManualFocusSupported || camera.isSimulator
                    )

                    FilmTransportSection(
                        length: $rollLength,
                        frameCount: roll.frameCount,
                        remainingFrames: roll.remainingFrames,
                        isFull: roll.isFull,
                        isDeveloped: roll.isDeveloped,
                        isCapturing: isCapturing,
                        isWinding: isWinding,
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

                    if roll.isDeveloped {
                        Button {
                            activeSheet = .darkroom
                        } label: {
                            Label("View Developed Roll", systemImage: "photo.stack")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
        }
        .preferredColorScheme(.dark)
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .debugLab:
                EffectDebugView(toggles: $effectToggles)
            case .darkroom:
                NavigationStack {
                    Group {
                        if isDeveloping {
                            DarkroomProgressView(progress: developmentProgress, frameCount: roll.frameCount)
                        } else if let frames = roll.developedFrames {
                            ScrollView {
                                FilmGallerySection(
                                    frames: frames,
                                    savedFrameIDs: savedFrameIDs,
                                    isSaving: isSavingToPhotos,
                                    saveMessage: photoSaveMessage,
                                    saveAction: saveToPhotos
                                )
                                .padding(18)
                            }
                        } else {
                            DarkroomProgressView(progress: developmentProgress, frameCount: roll.frameCount)
                        }
                    }
                    .navigationTitle("Darkroom")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        if !isDeveloping {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { activeSheet = nil }
                            }
                        }
                    }
                }
                .interactiveDismissDisabled(isDeveloping)
                .preferredColorScheme(.dark)
            }
        }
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
        .onChange(of: effectToggles) { _, _ in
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
            toggles: effectToggles,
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
        cameraSounds.playShutter(signature: selectedCamera.shutterSignature)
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
            scene = decodedScene.replacingDepthMap(
                payload.depthMap,
                fallbackMeters: settings.focusDistanceMeters
            )
        }

        let frame = LatentFilmFrame(
            scene: scene,
            settings: settings,
            lens: selectedLens,
            meteredEV100: camera.meteredEV100
        )
        guard roll.append(frame) else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        cameraSounds.playFilmAdvance()
        isWinding = true
        Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 80_000_000)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                try await Task.sleep(nanoseconds: 300_000_000)
            } catch {
                return
            }
            withAnimation(.easeOut(duration: 0.15)) {
                isWinding = false
            }
        }
    }

    private func developRoll() {
        guard roll.isFull, !roll.isDeveloped, !isDeveloping else { return }
        isDeveloping = true
        developmentProgress = 0
        captureError = nil
        activeSheet = .darkroom

        let frames = roll.latentFrames
        let film = catalog.film(id: roll.filmID)
        let pipeline = pipeline
        let (progressStream, progressContinuation) = AsyncStream<Double>.makeStream()
        let renderTask = Task.detached(priority: .userInitiated) { [frames, film, pipeline, progressContinuation] () -> [DevelopedFilmFrame]? in
            defer { progressContinuation.finish() }
            var developedFrames: [DevelopedFilmFrame] = []
            developedFrames.reserveCapacity(frames.count)

            for (index, frame) in frames.enumerated() {
                guard let image = pipeline.render(
                    scene: frame.scene,
                    film: film,
                    lens: frame.lens,
                    settings: frame.settings,
                    toggles: .allOn,
                    meteredEV100: frame.meteredEV100,
                    frameSeed: frame.grainSeed
                ) else { return nil }
                developedFrames.append(DevelopedFilmFrame(id: frame.id, image: image, frameNumber: index + 1))
                progressContinuation.yield(Double(index + 1) / Double(frames.count))
            }
            return developedFrames
        }

        Task { @MainActor in
            for await progress in progressStream {
                developmentProgress = progress
            }

            guard let developedFrames = await renderTask.value,
                  roll.installDevelopedFrames(developedFrames) else {
                captureError = "The roll could not be developed. Your latent exposures are safe; try again."
                isDeveloping = false
                activeSheet = nil
                return
            }
            developmentProgress = 1
            isDeveloping = false
            selectedFilmID = roll.filmID
            activeSheet = .darkroom
        }
    }

    private func startNewRoll() {
        roll = FilmRoll(length: rollLength, filmID: selectedFilmID)
        savedFrameIDs = []
        activeSheet = nil
    }

    private func saveToPhotos(_ frames: [DevelopedFilmFrame]) {
        guard !frames.isEmpty, !isSavingToPhotos else { return }
        isSavingToPhotos = true
        photoSaveMessage = nil

        Task { @MainActor in
            defer { isSavingToPhotos = false }
            do {
                let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
                let granted: Bool
                if status == .authorized || status == .limited {
                    granted = true
                } else if status == .notDetermined {
                    granted = await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized
                } else {
                    granted = false
                }

                guard granted else {
                    photoSaveMessage = "Allow Halide Roll to add photos in Settings to save scans."
                    return
                }

                try await PHPhotoLibrary.shared().performChanges {
                    for frame in frames {
                        PHAssetChangeRequest.creationRequestForAsset(from: UIImage(cgImage: frame.image))
                    }
                }
                savedFrameIDs.formUnion(frames.map(\.id))
                photoSaveMessage = String(localized: "Saved \(frames.count) scan(s) to Photos.")
            } catch {
                photoSaveMessage = "Photos could not save these scans: \(error.localizedDescription)"
            }
        }
    }
}

private struct CameraHeaderView: View {
    let status: String
    let debugAction: () -> Void

    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text("HALIDE ROLL")
                    .font(.system(.title3, design: .rounded, weight: .bold))
                    .tracking(2.1)
                Text(status.uppercased())
                    .font(.caption2.monospaced().weight(.medium))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer()
            Button(action: debugAction) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 38, height: 38)
                    .background(.white.opacity(0.07), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open effect Debug Lab")
        }
        .foregroundStyle(.white)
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
            RoundedRectangle(cornerRadius: 13)
                .fill(Color(red: 0.025, green: 0.03, blue: 0.028))
            if isSimulator, let simulatorImage {
                Image(decorative: simulatorImage, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity)
                    .clipped()
            } else if let processedImage {
                Image(decorative: processedImage, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity)
                    .clipped()
            } else {
                ProgressView().tint(.white.opacity(0.7))
            }
            RoundedRectangle(cornerRadius: 5)
                .stroke(.white.opacity(0.36), lineWidth: 1)
                .padding(10)
                .padding(.horizontal, CGFloat((1 - viewfinderCoverage) * 30))
            VStack {
                HStack {
                    Circle().fill(.red.opacity(0.85)).frame(width: 6, height: 6)
                    Text("LIVE")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                    Spacer()
                    Image(systemName: "sun.max")
                        .font(.system(size: 10, weight: .medium))
                }
                Spacer()
                HStack {
                    Text("35MM · NEGATIVE PREVIEW")
                        .font(.system(size: 8, weight: .medium, design: .monospaced))
                    Spacer()
                    Image(systemName: "viewfinder")
                        .font(.system(size: 12))
                }
            }
            .foregroundStyle(.white.opacity(0.8))
            .padding(15)
        }
        .frame(height: 238)
        .clipShape(RoundedRectangle(cornerRadius: 13))
        .overlay {
            RoundedRectangle(cornerRadius: 13)
                .stroke(.white.opacity(0.12), lineWidth: 1)
        }
        .accessibilityLabel("Processed live film viewfinder")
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
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                SectionEyebrow(title: "LOADOUT")
                Spacer()
                if isLocked {
                    Label("ROLL LOADED", systemImage: "lock.fill")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            HStack(spacing: 8) {
                Menu {
                    ForEach(cameras) { camera in
                        Button {
                            selectedCameraID = camera.id
                            onCameraChanged(camera)
                        } label: {
                            Label(camera.name, systemImage: camera.id == selectedCameraID ? "checkmark" : "camera")
                        }
                    }
                } label: {
                    GearPickerTile(title: "BODY", value: selectedCamera.name, accentHex: selectedCamera.accentHex)
                }
                .disabled(isLocked)

                Menu {
                    ForEach(lenses) { lens in
                        Button {
                            selectedLensID = lens.id
                        } label: {
                            Label(lens.name, systemImage: lens.id == selectedLensID ? "checkmark" : "camera.macro")
                        }
                    }
                } label: {
                    GearPickerTile(title: "LENS", value: selectedLens.name, accentHex: selectedCamera.accentHex)
                }
                .disabled(isLocked)
            }
            Menu {
                ForEach(films) { film in
                    Button {
                        selectedFilmID = film.id
                    } label: {
                        Label(film.name, systemImage: film.id == selectedFilmID ? "checkmark" : "film")
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(hex: selectedFilm.accentHex))
                        .frame(width: 4, height: 29)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("FILM STOCK")
                            .font(.system(size: 8, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.48))
                        Text(selectedFilm.name)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    Spacer()
                    Text("ISO \(selectedFilm.baseISO)")
                        .font(.caption.monospaced().weight(.medium))
                        .foregroundStyle(.white.opacity(0.7))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.45))
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
            }
            .disabled(isLocked)
            if isLocked {
                Text("Develop this roll, then load a new one to change equipment.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct GearPickerTile: View {
    let title: String
    let value: String
    let accentHex: String

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color(hex: accentHex))
                .frame(width: 4, height: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 8, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.48))
                Text(value)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white.opacity(0.45))
        }
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity, minHeight: 48)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct ExposureControlSection: View {
    @Binding var settings: CameraSettings
    let lens: LensProfile
    let meteredEV100: Float
    let supportsManualFocus: Bool

    private var focusDistanceBinding: Binding<Double> {
        Binding(
            get: { Double(settings.focusDistanceMeters) },
            set: { settings.focusDistanceMeters = Float($0) }
        )
    }

    private var focusDistanceRange: ClosedRange<Double> {
        Double(lens.minFocusDistanceM)...12.0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionEyebrow(title: "EXPOSURE")
            HStack(spacing: 8) {
                Menu {
                    ForEach(settings.apertureOptions(for: lens), id: \.self) { value in
                        Button("f/\(value, format: .number.precision(.fractionLength(1)))") {
                            settings.aperture = value
                        }
                    }
                } label: {
                    GearValueControl(title: "APERTURE", value: "f/\(settings.aperture, format: .number.precision(.fractionLength(1)))")
                }
                Menu {
                    ForEach(ExposureScale.shutterSpeeds, id: \.self) { value in
                        Button(ExposureScale.shutterLabel(value)) { settings.shutterSeconds = value }
                    }
                } label: {
                    GearValueControl(title: "SHUTTER", value: ExposureScale.shutterLabel(settings.shutterSeconds))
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
            HStack(spacing: 8) {
                Toggle("Manual focus", isOn: $settings.manualFocusEnabled)
                    .disabled(!supportsManualFocus)
                Spacer(minLength: 8)
                Text("\(settings.focusDistanceMeters, format: .number.precision(.fractionLength(1))) m")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Slider(value: focusDistanceBinding, in: focusDistanceRange)
                .disabled(!settings.manualFocusEnabled || !supportsManualFocus)
                .accessibilityLabel("Focus distance")
            if !supportsManualFocus {
                Text("Manual focus is not available on this camera.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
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
    let isWinding: Bool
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
                FilmAdvanceLever(isAdvancing: isWinding)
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

private struct FilmAdvanceLever: View {
    let isAdvancing: Bool

    var body: some View {
        ZStack(alignment: .bottom) {
            Circle()
                .fill(Color(red: 0.32, green: 0.30, blue: 0.27))
                .frame(width: 14, height: 14)
            Capsule()
                .fill(LinearGradient(colors: [.white.opacity(0.8), .white.opacity(0.3)], startPoint: .top, endPoint: .bottom))
                .frame(width: 5, height: 25)
                .offset(y: -5)
                .rotationEffect(.degrees(isAdvancing ? 42 : -24), anchor: .bottom)
        }
        .frame(width: 34, height: 46)
        .animation(.spring(response: 0.24, dampingFraction: 0.62), value: isAdvancing)
        .accessibilityHidden(true)
    }
}

private struct FilmGallerySection: View {
    let frames: [DevelopedFilmFrame]
    let savedFrameIDs: Set<UUID>
    let isSaving: Bool
    let saveMessage: LocalizedStringResource?
    let saveAction: ([DevelopedFilmFrame]) -> Void

    private let columns = [GridItem(.adaptive(minimum: 140), spacing: 10)]

    private var unsavedFrames: [DevelopedFilmFrame] {
        frames.filter { !savedFrameIDs.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionEyebrow(title: "DEVELOPED NEGATIVES")

            Button {
                saveAction(unsavedFrames)
            } label: {
                if isSaving {
                    Label("Saving to Photos", systemImage: "hourglass")
                } else {
                    Label("Save Remaining to Photos", systemImage: "square.and.arrow.down")
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 0.68, green: 0.35, blue: 0.17))
            .disabled(isSaving || unsavedFrames.isEmpty)

            if let saveMessage {
                Text(saveMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(frames) { frame in
                    VStack(alignment: .leading, spacing: 6) {
                        Image(decorative: frame.image, scale: 1)
                            .resizable()
                            .aspectRatio(CGFloat(frame.image.width) / CGFloat(frame.image.height), contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                        HStack {
                            Text("FRAME \(frame.frameNumber)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Button {
                                saveAction([frame])
                            } label: {
                                Image(systemName: savedFrameIDs.contains(frame.id) ? "checkmark.circle.fill" : "square.and.arrow.down")
                            }
                            .buttonStyle(.plain)
                            .disabled(isSaving || savedFrameIDs.contains(frame.id))
                            .accessibilityLabel(
                                savedFrameIDs.contains(frame.id)
                                    ? Text("Frame saved to Photos")
                                    : Text("Save frame \(frame.frameNumber) to Photos")
                            )
                        }
                    }
                }
            }
        }
    }
}

private struct DarkroomProgressView: View {
    let progress: Double
    let frameCount: Int

    private var completedFrames: Int {
        min(frameCount, Int((progress * Double(frameCount)).rounded(.down)))
    }

    var body: some View {
        ZStack {
            Color(red: 0.12, green: 0.018, blue: 0.025)
                .ignoresSafeArea()
            VStack(spacing: 22) {
                Image(systemName: "drop.fill")
                    .font(.system(size: 38))
                    .foregroundStyle(Color(red: 0.93, green: 0.43, blue: 0.22))
                    .accessibilityHidden(true)
                Text("THE DARKROOM")
                    .font(.caption.monospaced().weight(.semibold))
                    .tracking(3)
                    .foregroundStyle(.white.opacity(0.7))
                Text("Developing your roll")
                    .font(.title2.weight(.medium))
                    .multilineTextAlignment(.center)
                ProgressView(value: progress)
                    .tint(Color(red: 0.93, green: 0.43, blue: 0.22))
                    .frame(maxWidth: 280)
