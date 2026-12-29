# Halide Roll Implementation Status

Last updated: 2026-12-29 (portrait preview orientation fix)

## Implemented in this pass

- Replaced the static film preview screen with a camera viewfinder, synthetic scene fallback on Simulator, and shutter capture flow.
- Added camera privacy usage text to the MyApp target.
- Added camera body, lens, film, roll-length (24/36), aperture, shutter, and ISO controls. Lens selection constrains the aperture menu; loaded gear is locked after the first exposure.
- Added an in-memory film-roll state machine. It rejects exposures after capacity, keeps captures latent until a full roll develops, renders the full roll through `MetalFilmPipeline`, and only then exposes a gallery.
- Captures retain per-frame scene, exposure settings, lens, and meter EV. Simulator captures reuse the synthetic linear scene; device captures decode photo data at up to 640 pixels per side.
- Added shutter haptics and a focused roll lifecycle test.
- The default shutter was changed to 1/500s to better match the existing 9.8 EV100 meter default.
- Added linear-light halation from neighboring highlight energy after exposure/spectral response and before film curves, with per-stock threshold, radius, tint, and strength.
- Added deterministic, frame-seeded density-dependent grain after film response/crosstalk and before scan inversion, with ISO scaling, stock density envelope, size, color variation, and monochrome grain behavior.
- Implemented matching halation and grain passes in the CPU fallback and connected a distinct grain seed to each latent exposure.
- Wired JSON lens profiles into lens rendering in both the Metal shader and CPU fallback: focal-length framing relative to 35mm, Brown-Conrady radial distortion, lateral red/blue separation, aperture-dependent edge softness, normalized corner vignetting, highlight bloom, tinted ghost flare, and coating warmth.
- Extended lens math coverage with assertions for distortion direction and chromatic channel separation.
- Added depth-map-driven circle-of-confusion blur and blade-shaped bokeh to the Metal shader and CPU fallback. Aperture, focal length, focus distance, and lens blade count shape the rendered blur; malformed/missing depth arrays safely fall back to the focus plane.
- Fixed preview routing: Simulator no longer shows a one-time unprocessed synthetic image, and device viewfinder frames no longer bypass the film pipeline. Both preview sources now render through selected film, lens, and exposure settings; device previews are rendered at up to 24 fps and intermediate render requests coalesce to the latest frame. Meter-driven SwiftUI updates are capped at 4 Hz. Focal length controls a 35mm-reference crop, camera-body viewfinder coverage is shown with a body-specific frame guide, and live video buffers are rotated for portrait interface orientation.
- Added an explanation when body/lens/film controls are locked after the first exposure, directing users to develop and load a new roll before changing equipment.

## Current limitations / follow-up work

1. Simulator verification confirms selectors work on a fresh roll: 85mm visibly tightens framing, Graphite changes the preview to monochrome/grainier, and body changes select their default lens and alter the viewfinder coverage guide. Aperture changes render through the depth-of-field stage; changing f/2 to f/16 with exposure compensation produced a measurable image difference, though the preview blur appeared subtle. The portrait-oriented layout remains fitted in Simulator. After one exposure, gear locks and the explanation is visible. UI interactions responded promptly. The Simulator's synthetic preview is static; live-frame rotation and camera capture still need iPhone verification. Earlier device interaction reported a crash with SpringBoard visible.
2. Xcode builds successfully; the runtime shader rendered with Metal available. A 35mm-versus-85mm render comparison showed substantial pixel differences. Preview uses processed 480-pixel frames at up to 24 fps. An 8-second Time Profiler run on the idle Simulator captured only 16 ms of app CPU activity, so it did not characterize live camera performance.
3. Aperture DoF/bokeh currently has a flat 2m depth fallback for device previews and decoded photos, so depth-dependent blur there is limited until AVDepthData decoding is connected. Aperture starbursts, shutter motion blur, and multi-frame slow shutter effects remain unimplemented.
4. Add a debug screen for effect toggles and rendering-behavior coverage.
5. Add manual focus UI and decode AVDepthData into the renderer's depth map; current device preview and RAW decode use a flat fallback depth map.
6. Add shutter audio and winding behavior. Haptics are present; shutter sound is not.
7. The developed gallery and latent roll are in memory only. Add persistence/export and a dedicated roll/gallery flow.
8. Investigate the HalideRollTests host/link configuration. `BuildProject(buildForTesting: true)` succeeded on the iPhone 17 Simulator, but `RunAllTests` previously failed while linking with undefined symbols for MyApp module types/functions, before assertions ran. Tests were not run in this pass.
9. Validate RAW availability, camera permission flow, exposure controls, depth delivery, portrait/landscape live and captured image orientation, 36-frame memory use, and lens effect quality on iPhone hardware.

## Relevant files

- `MyApp/ContentView.swift`: camera screen, selectors, exposure controls, roll transport, and developed gallery.
- `MyApp/Camera/CameraController.swift`: AVFoundation camera session and capture handling.
- `MyApp/Models/CaptureSettings.swift`: exposure/effect settings and in-memory roll/frame models.
- `MyApp/Pipeline/MetalFilmPipeline.swift`: Metal render and RAW/image decode entry points.
- `MyApp/Pipeline/FilmPipelineSource.swift`: runtime Metal shader source.
- `MyApp/Pipeline/PipelineMath.swift`: deterministic exposure and film/lens math.
- `HalideRollTests/HalideRollTests.swift`: pipeline math tests and roll lifecycle test.
