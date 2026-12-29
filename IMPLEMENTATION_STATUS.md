# Halide Roll Implementation Status

Last updated: 2026-12-29

## Implemented in this pass

- Replaced the static film preview screen with a camera viewfinder, synthetic scene fallback on Simulator, and shutter capture flow.
- Added camera privacy usage text to the MyApp target.
- Added camera body, lens, film, roll-length (24/36), aperture, shutter, and ISO controls. Lens selection constrains the aperture menu; loaded gear is locked after the first exposure.
- Added an in-memory film-roll state machine. It rejects exposures after capacity, keeps captures latent until a full roll develops, renders the full roll through `MetalFilmPipeline`, and only then exposes a gallery.
- Captures retain per-frame scene, exposure settings, lens, and meter EV. Simulator captures reuse the synthetic linear scene; device captures decode photo data at up to 640 pixels per side.
- Added shutter haptics and a focused roll lifecycle test.
- The default shutter was changed to 1/500s to better match the existing 9.8 EV100 meter default.

## Current limitations / follow-up work

1. Runtime verification is unresolved. The app built for iPhone Simulator, but DeviceInteraction reported the app as crashed and displayed SpringBoard instead of the app. Available console output had no decisive crash stack; investigate launch/runtime logs before claiming camera capture works.
2. The current Metal shader applies the existing spectral transform, film characteristic curve, and scan mapping. Halation, grain, lens distortion/softness/vignetting/CA/flare, depth-of-field/bokeh, and shutter motion effects are represented by parameters/math but are not yet executed by the GPU shader.
3. Add a debug screen for effect toggles and tests for the full rendering behavior.
4. Add manual focus UI and depth-map decoding/DoF processing; current device decode uses a flat fallback depth map.
5. Add shutter audio and winding behavior. Haptics are present; shutter sound is not.
6. The developed gallery and latent roll are in memory only. Add persistence/export and a dedicated roll/gallery flow.
7. Investigate the HalideRollTests host/link configuration. `BuildProject(buildForTesting: true)` succeeded on the iPhone 17 Simulator, but `RunAllTests` failed while linking with undefined symbols for MyApp module types/functions, before any test assertions ran. Further test runs were skipped per request.
8. Validate real-device Bayer RAW availability, camera permission flow, exposure controls, depth delivery, memory use for 36-frame rolls, and image orientation on iPhone hardware.

## Relevant files

- `MyApp/ContentView.swift`: camera screen, selectors, exposure controls, roll transport, and developed gallery.
- `MyApp/Camera/CameraController.swift`: AVFoundation camera session and capture handling.
- `MyApp/Models/CaptureSettings.swift`: exposure/effect settings and in-memory roll/frame models.
- `MyApp/Pipeline/MetalFilmPipeline.swift`: Metal render and RAW/image decode entry points.
- `MyApp/Pipeline/FilmPipelineSource.swift`: runtime Metal shader source.
- `MyApp/Pipeline/PipelineMath.swift`: deterministic exposure and film/lens math.
- `HalideRollTests/HalideRollTests.swift`: pipeline math tests and roll lifecycle test.
