import AVFoundation
import Photos
import SwiftUI
import UIKit

private struct FilmDevelopmentResult: Sendable {
    let frames: [DevelopedFilmFrame]
    let usedPreviewFallback: Bool
}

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
    @State private var rollPersistence = FilmRollPersistence()
    @State private var simulatorScene = SyntheticSceneGenerator.makeTestScene(width: 480, height: 320)
    @State private var simulatorPreviewImage: CGImage?
    @State private var previewRenderer = FilmPreviewRenderer()
    @State private var isCapturing = false
    @State private var isWinding = false
    @State private var isDeveloping = false
    @State private var isRestoringRoll = true
    @State private var isPreparingNewRoll = false
    @State private var showingPartialDevelopConfirmation = false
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
    private var canCapture: Bool {
        camera.isSimulator || (camera.isAuthorized && camera.isRunning)
    }

    var body: some View {
        ZStack {
            Color(red: 0.07, green: 0.07, blue: 0.065).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 9) {
                    CameraHeaderView(status: camera.statusMessage) {
                        activeSheet = .debugLab
                    }

                    CameraViewfinderSection(
                        session: camera.session,
                        isSimulator: camera.isSimulator,
                        previewRenderer: previewRenderer,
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
                        camera: camera,
                        supportsManualFocus: camera.isManualFocusSupported || camera.isSimulator
                    )

                    FilmTransportSection(
                        length: $rollLength,
                        frameCount: roll.frameCount,
                        remainingFrames: roll.remainingFrames,
                        isFull: roll.isFull,
                        canDevelop: roll.canDevelop,
                        isDeveloped: roll.isDeveloped,
                        canCapture: canCapture,
                        isCapturing: isCapturing,
                        isWinding: isWinding,
                        isRestoringRoll: isRestoringRoll,
                        isPreparingNewRoll: isPreparingNewRoll,
                        isDeveloping: isDeveloping,
                        canChangeLength: !gearIsLocked,
                        captureAction: { Task { await captureFrame() } },
                        developAction: {
                            if roll.isFull {
                                developRoll()
                            } else {
                                showingPartialDevelopConfirmation = true
                            }
                        },
                        newRollAction: { Task { await startNewRoll() } }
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
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 20)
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
        .confirmationDialog(
            "Develop this partial roll?",
            isPresented: $showingPartialDevelopConfirmation,
            titleVisibility: .visible
        ) {
            Button("Develop Partial Roll") { developRoll() }
            Button("Keep Shooting", role: .cancel) {}
        } message: {
            Text("Developing now will end this roll. You won't be able to add more photos.")
        }
        .task {
            do {
                if let restored = try await rollPersistence.restore() {
                    roll = restored.roll
                    selectedCameraID = restored.cameraID
                    selectedLensID = restored.lensID
                    selectedFilmID = restored.roll.filmID
                    rollLength = restored.roll.length
                    savedFrameIDs = restored.savedFrameIDs
                    settings = restored.roll.latentFrames.last?.settings ?? settings
                }
            } catch {
                NSLog("Could not restore the saved roll: %@", String(describing: error))
                captureError = "The saved roll could not be restored. Its files have not been deleted."
            }
            simulatorPreviewImage = SyntheticSceneGenerator.makeSRGBPreviewImage(from: simulatorScene)
            await camera.requestAndStart()
            camera.applyHardwareSettings(settings, lens: selectedLens)
            refreshPreview()
            isRestoringRoll = false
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

        let frameID = UUID()
        let scene: SyntheticLinearScene
        let frameMeteredEV100: Float
        if camera.isSimulator {
            scene = simulatorScene
            frameMeteredEV100 = camera.meteredEV100
        } else {
            guard let payload = await camera.captureLatentFrame(),
                  let imageData = payload.imageData,
                  let decodedScene = pipeline.decodeLinearScene(from: imageData, maxDimension: 640) else {
                captureError = "The photo could not be captured or decoded. Try again."
                return
            }
            if payload.isBayerRAW {
                do {
                    try await rollPersistence.saveRawDNG(imageData, for: frameID)
                } catch {
                    NSLog("Could not save the original RAW capture: %@", String(describing: error))
                    captureError = "The photo was captured, but its original RAW file could not be backed up."
                }
            }
            frameMeteredEV100 = payload.meteredEV100
            scene = decodedScene.replacingDepthMap(
                payload.depthMap,
                fallbackMeters: settings.focusDistanceMeters
            )
        }

        let frame = LatentFilmFrame(
            id: frameID,
            scene: scene,
            settings: settings,
            lens: selectedLens,
            meteredEV100: frameMeteredEV100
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
        do {
            try await rollPersistence.save(
                roll: roll,
                cameraID: selectedCameraID,
                lensID: selectedLensID,
                savedFrameIDs: savedFrameIDs
            )
        } catch {
            NSLog("Could not persist the captured roll: %@", String(describing: error))
            captureError = "This exposure is available until the app closes, but its backup could not be saved."
        }
    }

    private func developRoll() {
        guard roll.canDevelop, !isDeveloping else { return }
        isDeveloping = true
        developmentProgress = 0
        captureError = nil
        photoSaveMessage = nil
        activeSheet = .darkroom

        let frames = roll.latentFrames
        let film = catalog.film(id: roll.filmID)
        let pipeline = pipeline
        let persistence = rollPersistence
        let (progressStream, progressContinuation) = AsyncStream<Double>.makeStream()
        let renderTask = Task.detached(priority: .userInitiated) { [frames, film, pipeline, persistence, progressContinuation] () -> FilmDevelopmentResult? in
            defer { progressContinuation.finish() }
            var developedFrames: [DevelopedFilmFrame] = []
            developedFrames.reserveCapacity(frames.count)
            var usedPreviewFallback = false

            for (index, frame) in frames.enumerated() {
                var developedFrame: DevelopedFilmFrame?
                do {
                    if let rawURL = try await persistence.rawDNGURL(for: frame.id) {
                        do {
                            let rawData = try Data(contentsOf: rawURL, options: .mappedIfSafe)
                            let outputURL = try await persistence.prepareDevelopedFrameURL(for: frame.id)
                            let didRender = try pipeline.render(
                                rawDNGData: rawData,
                                depthScene: frame.scene,
                                outputURL: outputURL,
                                film: film,
                                lens: frame.lens,
                                settings: frame.settings,
                                meteredEV100: frame.meteredEV100,
                                frameSeed: frame.grainSeed
                            )
                            if didRender {
                                developedFrame = try await persistence.finalizeDevelopedFrame(
                                    frameID: frame.id,
                                    frameNumber: index + 1
                                )
                            } else {
                                NSLog("Full-resolution RAW development failed for frame %d; using its scene backup.", index + 1)
                                usedPreviewFallback = true
                            }
                        } catch {
                            NSLog("Full-resolution RAW development failed for frame %d: %@", index + 1, String(describing: error))
                            usedPreviewFallback = true
                        }
                    } else {
                        usedPreviewFallback = true
                    }
                } catch {
                    NSLog("Could not locate RAW DNG for frame %d: %@", index + 1, String(describing: error))
                    usedPreviewFallback = true
                }

                if developedFrame == nil {
                    guard let image = pipeline.render(
                        scene: frame.scene,
                        film: film,
                        lens: frame.lens,
                        settings: frame.settings,
                        toggles: .allOn,
                        meteredEV100: frame.meteredEV100,
                        frameSeed: frame.grainSeed
                    ) else {
                        return nil
                    }
                    do {
                        developedFrame = try await persistence.storeDevelopedFrame(
                            image,
                            frameID: frame.id,
                            frameNumber: index + 1
                        )
                    } catch {
                        NSLog("Could not store developed frame %d: %@", index + 1, String(describing: error))
                        return nil
                    }
                }
                guard let developedFrame else { return nil }
                developedFrames.append(developedFrame)
                progressContinuation.yield(Double(index + 1) / Double(frames.count))
            }
            return FilmDevelopmentResult(frames: developedFrames, usedPreviewFallback: usedPreviewFallback)
        }

        Task { @MainActor in
            for await progress in progressStream {
                developmentProgress = progress
            }

            guard let result = await renderTask.value,
                  roll.installDevelopedFrames(result.frames) else {
                captureError = "The roll could not be developed. Your exposures are still safe."
                isDeveloping = false
                activeSheet = nil
                return
            }
            if result.usedPreviewFallback {
                photoSaveMessage = "Some photos used saved scene previews because full-resolution RAW was unavailable."
            }
            do {
                try await rollPersistence.save(
                    roll: roll,
                    cameraID: selectedCameraID,
                    lensID: selectedLensID,
                    savedFrameIDs: savedFrameIDs
                )
            } catch {
                NSLog("Could not persist the developed roll: %@", String(describing: error))
                photoSaveMessage = "The roll developed, but its backup could not be saved."
            }
            isDeveloping = false
        }
    }

    private func saveToPhotos(_ frames: [DevelopedFilmFrame]) {
        let framesToSave = frames.filter { !savedFrameIDs.contains($0.id) }
        guard !framesToSave.isEmpty, !isSavingToPhotos else { return }
        guard !framesToSave.contains(where: { frame in
            guard let url = frame.fullResolutionFileURL else { return false }
            return !FileManager.default.fileExists(atPath: url.path)
        }) else {
            photoSaveMessage = "A developed scan file is missing from this device. The roll backup was kept."
            return
        }
        isSavingToPhotos = true
        photoSaveMessage = nil

        Task {
            let authorization = await requestPhotoAddAuthorization()
            guard authorization == .authorized || authorization == .limited else {
                photoSaveMessage = "Allow Halide Roll to add photos in Settings before saving scans."
                isSavingToPhotos = false
                return
            }

            do {
                try await addFramesToPhotoLibrary(framesToSave)
                savedFrameIDs.formUnion(framesToSave.map(\.id))
                do {
                    try await rollPersistence.save(
                        roll: roll,
                        cameraID: selectedCameraID,
                        lensID: selectedLensID,
                        savedFrameIDs: savedFrameIDs
                    )
                } catch {
                    NSLog("Photos export succeeded, but saved status could not be persisted: %@", String(describing: error))
                    photoSaveMessage = "The scans were saved to Photos, but their saved status could not be remembered."
                }
                if photoSaveMessage == nil {
                    photoSaveMessage = "Saved \(framesToSave.count) scans to Photos."
                }
            } catch {
                NSLog("Failed to save developed scans to Photos: %@", error.localizedDescription)
                photoSaveMessage = "Could not save scans to Photos. Check Photos access in Settings and try again."
            }
            isSavingToPhotos = false
        }
    }

    private func requestPhotoAddAuthorization() async -> PHAuthorizationStatus {
        await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func addFramesToPhotoLibrary(_ frames: [DevelopedFilmFrame]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges {
                for frame in frames {
                    if let url = frame.fullResolutionFileURL {
                        PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: nil)
                    } else {
                        PHAssetChangeRequest.creationRequestForAsset(from: UIImage(cgImage: frame.image))
                    }
                }
            } completionHandler: { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: PhotoLibrarySaveError.changeNotApplied)
                }
            }
        }
    }

    private func startNewRoll() async {
        guard !isPreparingNewRoll else { return }
        isPreparingNewRoll = true
        defer { isPreparingNewRoll = false }
        do {
            try await rollPersistence.clear()
        } catch {
            NSLog("Could not clear the previous roll backup: %@", String(describing: error))
            captureError = "The previous roll backup could not be cleared; it remains on this device."
            return
        }
        selectedFilmID = roll.filmID
        roll = FilmRoll(length: rollLength, filmID: selectedFilmID)
        savedFrameIDs.removeAll()
        photoSaveMessage = nil
        captureError = nil
    }
}

private struct CameraHeaderView: View {
    let status: LocalizedStringResource
    let debugAction: () -> Void

    var body: some View {
        ZStack(alignment: .trailing) {
            VStack(spacing: 3) {
                Text("HALIDE ROLL")
                    .font(.caption.monospaced().weight(.semibold))
                    .tracking(3)
                    .foregroundStyle(.secondary)
                Text(status)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.white.opacity(0.65))
            }
            .frame(maxWidth: .infinity)

            Button(action: debugAction) {
                Image(systemName: "slider.horizontal.3")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.75))
            .accessibilityLabel("Debug Lab")
        }
    }
}

private struct EffectDebugView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var toggles: EffectToggles

    var body: some View {
        NavigationStack {
            Form {
                Section("Preview") {
                    Text("Debug toggles apply to the live preview only. Captured rolls use the full pipeline.", comment: "Explains that effect switches are for preview inspection and do not change captured film development.")
                }

                Section("Lens") {
                    Toggle("Enable lens effects", isOn: $toggles.lensEffects)
                    Toggle("Distortion", isOn: $toggles.distortion)
                        .disabled(!toggles.lensEffects)
                    Toggle("Corner softness", isOn: $toggles.cornerSoftness)
                        .disabled(!toggles.lensEffects)
                    Toggle("Vignetting", isOn: $toggles.vignetting)
                        .disabled(!toggles.lensEffects)
                    Toggle("Chromatic aberration", isOn: $toggles.chromaticAberration)
                        .disabled(!toggles.lensEffects)
                    Toggle("Flare and bloom", isOn: $toggles.flareAndBloom)
                        .disabled(!toggles.lensEffects)
                }

                Section("Aperture") {
                    Toggle("Enable aperture effects", isOn: $toggles.apertureEffects)
                    Toggle("Depth of field and bokeh", isOn: $toggles.depthOfField)
                        .disabled(!toggles.apertureEffects)
                    Toggle("Starbursts", isOn: $toggles.starbursts)
                        .disabled(!toggles.apertureEffects)
                }

                Section("Shutter") {
                    Toggle("Enable shutter effects", isOn: $toggles.shutterEffects)
                    Toggle("Motion blur", isOn: $toggles.motionBlur)
                        .disabled(!toggles.shutterEffects)
                }

                Section("Film") {
                    Toggle("Film exposure", isOn: $toggles.filmExposure)
                    Toggle("Halation", isOn: $toggles.halation)
                    Toggle("Film response", isOn: $toggles.filmResponse)
                    Toggle("Reciprocity failure", isOn: $toggles.reciprocityFailure)
                    Toggle("Color crosstalk", isOn: $toggles.crosstalk)
                    Toggle("Grain", isOn: $toggles.grain)
                    Toggle("Development and scan", isOn: $toggles.developmentAndScan)
                }
            }
            .navigationTitle("Debug Lab")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Enable All") { toggles = .allOn }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct CameraViewfinderSection: View {
    let session: AVCaptureSession
    let isSimulator: Bool
    let previewRenderer: FilmPreviewRenderer
    let simulatorImage: CGImage?
    let viewfinderCoverage: Double

    var body: some View {
        let processedImage = previewRenderer.image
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
        VStack(alignment: .leading, spacing: 6) {
            SectionEyebrow(title: "LOAD YOUR CAMERA")
            HStack(spacing: 6) {
                Menu {
                    Picker("Camera", selection: $selectedCameraID) {
                        ForEach(cameras) { camera in
                            Text(camera.name).tag(camera.id)
                        }
                    }
                } label: {
                    GearValueControl(title: "BODY", value: selectedCamera.name, systemImage: "camera.fill")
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
                    GearValueControl(title: "LENS", value: selectedLens.name, systemImage: "camera.aperture")
                }

                Menu {
                    Picker("Film Stock", selection: $selectedFilmID) {
                        ForEach(films) { film in
                            Text(film.name).tag(film.id)
                        }
                    }
                } label: {
                    GearValueControl(title: "FILM", value: selectedFilm.code, systemImage: "film")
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
    let camera: CameraController
    let supportsManualFocus: Bool

    private var focusDistanceBinding: Binding<Double> {
        Binding(
            get: { Double(settings.focusDistanceMeters) },
            set: { settings.focusDistanceMeters = Float($0) }
        )
    }

    private var focusDistanceRange: ClosedRange<Double> {
        Double(max(lens.minFocusDistanceM, 0.1))...15.0
    }

    var body: some View {
        let meteredEV100 = camera.meteredEV100
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionEyebrow(title: "EXPOSURE")
                Spacer()
                Text("METER EV \(meteredEV100, format: .number.precision(.fractionLength(1)))")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.white.opacity(0.65))
            }
            HStack(spacing: 6) {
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
    let canDevelop: Bool
    let isDeveloped: Bool
    let canCapture: Bool
    let isCapturing: Bool
    let isWinding: Bool
    let isRestoringRoll: Bool
    let isPreparingNewRoll: Bool
    let isDeveloping: Bool
    let canChangeLength: Bool
    let captureAction: () -> Void
    let developAction: () -> Void
    let newRollAction: () -> Void
    @State private var showingNewRollConfirmation = false

    var body: some View {
        VStack(spacing: 7) {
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

            ProgressView(value: Double(frameCount), total: Double(length.rawValue))
                .tint(Color(red: 0.68, green: 0.35, blue: 0.17))
                .accessibilityLabel("Film roll progress")

            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    if isRestoringRoll {
                        Text("RESTORING SAVED ROLL…")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Text("FRAME \(min(frameCount + 1, length.rawValue)) / \(length.rawValue)")
                        .font(.caption.monospaced().weight(.semibold))
                    Text("\(remainingFrames) exposures remaining")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: captureAction) {
                    ZStack {
                        Circle().fill(.white).frame(width: 54, height: 54)
                        Circle().strokeBorder(.black.opacity(0.75), lineWidth: 2).frame(width: 44, height: 44)
                        if isCapturing { ProgressView().tint(.black) }
                    }
                }
                .buttonStyle(.plain)
                .disabled(isRestoringRoll || isCapturing || isFull || isDeveloped || !canCapture)
                .accessibilityLabel("Take photo")
                FilmAdvanceLever(isAdvancing: isWinding)
            }

            if !canCapture && !isRestoringRoll {
                Text("The camera is unavailable. Check camera access and try again.", comment: "Explains why the shutter button is disabled when the camera cannot capture.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if canDevelop {
                VStack(spacing: 6) {
                    Button(action: developAction) {
                        Label(isDeveloping ? "DEVELOPING PHOTOS" : "DEVELOP PHOTOS", systemImage: "drop.fill")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 0.68, green: 0.35, blue: 0.17))
                    .disabled(isDeveloping || isRestoringRoll)

                    Text(isFull
                         ? "Your roll is full and ready to develop."
                         : "Develop now, or keep shooting until the roll is full.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else if isDeveloped {
                Button("LOAD A NEW ROLL") {
                    showingNewRollConfirmation = true
                }
                .frame(maxWidth: .infinity)
                .buttonStyle(.bordered)
                .disabled(isPreparingNewRoll)
                .confirmationDialog(
                    "Load a new roll?",
                    isPresented: $showingNewRollConfirmation,
                    titleVisibility: .visible
                ) {
                    Button("Load New Roll", role: .destructive, action: newRollAction)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(
                        "Starting a new roll deletes this roll's local RAW originals and developed scans. Copies exported to Photos are not deleted.",
                        comment: "Warns that loading a new roll permanently removes this roll's local files but does not remove Photos exports."
                    )
                }
            } else {
                Text("Take your first photo to unlock developing.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(11)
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
                    .accessibilityLabel("Roll development progress")
                Text("FRAME \(completedFrames) OF \(frameCount)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.white.opacity(0.7))
                Text("Your photographs stay hidden until development is complete.")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(28)
        }
    }
}

private struct GearValueControl: View {
    let title: String
    let value: String
    let systemImage: String?

    init(title: String, value: String, systemImage: String? = nil) {
        self.title = title
        self.value = value
        self.systemImage = systemImage
    }

    var body: some View {
        HStack(spacing: systemImage == nil ? 0 : 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .frame(width: 19)
                    .accessibilityHidden(true)
            }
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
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
