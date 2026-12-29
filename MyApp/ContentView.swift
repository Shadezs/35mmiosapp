import SwiftUI

struct ContentView: View {
    private let catalog = GearCatalog.shared
    private let pipeline = MetalFilmPipeline()
    @State private var selectedFilmID = "solis-400"
    @State private var settings = CameraSettings()
    @State private var previewImage: CGImage?
    @State private var scene = SyntheticSceneGenerator.makeTestScene(width: 480, height: 320)

    private var selectedFilm: FilmStock { catalog.film(id: selectedFilmID) }
    private var selectedLens: LensProfile { catalog.lens(id: "luminar-35") }

    var body: some View {
        ZStack {
            Color(red: 0.07, green: 0.07, blue: 0.065).ignoresSafeArea()
            VStack(spacing: 20) {
                Text("HALIDE ROLL")
                    .font(.caption.monospaced().weight(.semibold))
                    .tracking(3)
                    .foregroundStyle(.secondary)

                if let previewImage {
                    Image(decorative: previewImage, scale: 1.0)
                        .resizable()
                        .aspectRatio(3.0 / 2.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.18), lineWidth: 1))
                        .padding(.horizontal)
                }

                Picker("Film Stock", selection: $selectedFilmID) {
                    ForEach(catalog.films) { film in
                        Text(film.code).tag(film.id)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                Text(selectedFilm.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { renderPreview() }
        .onChange(of: selectedFilmID) { _, _ in renderPreview() }
    }

    private func renderPreview() {
        previewImage = pipeline.render(
            scene: scene,
            film: selectedFilm,
            lens: selectedLens,
            settings: settings,
            toggles: .allOn,
            meteredEV100: 9.8
        )
    }
}

#Preview {
    ContentView()
}
