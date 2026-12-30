# Halide Roll Implementation Status

Last updated: 2026-12-29 (shutter audio and film advance)

## Implemented in this pass

- Replaced the static film preview screen with a camera viewfinder, synthetic scene fallback on Simulator, and shutter capture flow.
- Added camera privacy usage text to the MyApp target.
- Added camera body, lens, film, roll-length (24/36), aperture, shutter, and ISO controls. Lens selection constrains the aperture menu; loaded gear is locked after the first exposure.
- Added an in-memory film-roll state machine. It rejects exposures after capacity, keeps captures latent until a full roll develops, renders the full roll through `MetalFilmPipeline`, and only then exposes a gallery.
- Captures retain per-frame scene, exposure settings, lens, and meter EV. Simulator captures reuse the synthetic linear scene; device captures decode photo data at up to 640 pixels per side.
- Added body-specific synthesized shutter audio keyed by the camera JSON `shutterSignature`, an audible ratcheting film-advance sound after a successful exposure, and a compact animated advance lever. The audio session mixes with other audio and follows the system silent setting; playback shuts down after the clips finish.
- Kept the existing medium capture haptic and added a lighter delayed advance haptic. Capture remains a single shutter tap, and no advance sound, animation, or haptic occurs if a frame was not appended.
- The default shutter was changed to 1/500s to better match the existing 9.8 EV100 meter default.
- Added linear-light halation from neighboring highlight energy after exposure/spectral response and before film curves, with per-stock threshold, radius, tint, and strength.
- Added deterministic, frame-seeded density-dependent grain after film response/crosstalk and before scan inversion, with ISO scaling, stock density envelope, size, color variation, and monochrome grain behavior.
- Implemented matching halation and grain passes in the CPU fallback and connected a distinct grain seed to each latent exposure.
- Wired JSON lens profiles into lens rendering in both the Metal shader and CPU fallback: focal-length framing relative to 35mm, Brown-Conrady radial distortion, lateral red/blue separation, aperture-dependent edge softness, normalized corner vignetting, highlight bloom, tinted ghost flare, and coating warmth.
- Extended lens math coverage with assertions for distortion direction and chromatic channel separation.
- Added depth-map-driven circle-of-confusion blur and blade-shaped bokeh to the Metal shader and CPU fallback. Aperture, focal length, focus distance, and lens blade count shape the rendered blur; malformed/missing depth arrays safely fall back to the focus plane.
- Added aperture diffraction starbursts in Metal and CPU fallback. Stopped-down apertures generate colored highlight streaks along blade-count-dependent axes; wide-open apertures do not add rays. Shader work is applied once per output pixel.
- Added live-preview camera-motion blur using Core Motion's filtered rotation rates in radians per second. The renderer integrates bounded samples along the motion vector in linear light, with blur distance scaled by selected shutter duration and focal length. Captured RAW photos continue to use the camera's physical exposure.
- Added bounded temporal integration for live slow-shutter previews: retains up to 10 color-only frames sampled at 10 Hz and blends up to 5 prior frames plus the current frame in linear light for shutter durations of 0.1s or longer. Simulator scenes and captured RAW development do not use this history; captured photos retain physical camera exposure.
- Added a viewfinder-accessible Debug Lab with switches for all 18 effect flags, grouped into lens, aperture, shutter, and film sections. Changes rerender the live preview; Enable All restores the full preview pipeline. Captures and roll development continue using all effects.
- Added a manual-focus toggle and distance slider. Supported cameras lock to the selected lens position; the focus distance also drives simulated depth of field.
- Connected supported live depth output to synchronized video frames and photo depth maps to capture decoding. DepthFloat32 values are resampled into each scene's pixel grid; missing, invalid, or unsupported depth safely falls back to the selected focus plane.
- Added asynchronous roll development off the main actor with per-frame progress in a dedicated darkroom sheet. The gallery/contact sheet appears only after every frame develops successfully; failed development keeps the latent exposures.
- Added per-frame and remaining-roll export to Photos using add-only authorization, visible saved states, and explicit denied/failed-save messages. Added the Photos add-only usage description to the app target.
- Fixed preview routing: Simulator no longer shows a one-time unprocessed synthetic image, and device viewfinder frames no longer bypass the film pipeline. Both preview sources now render through selected film, lens, and exposure settings; device previews are rendered at up to 24 fps and intermediate render requests coalesce to the latest frame. Meter-driven SwiftUI updates are capped at 4 Hz. Focal length controls a 35mm-reference crop, camera-body viewfinder coverage is shown with a body-specific frame guide, and live video buffers are rotated for portrait interface orientation.
- Added an explanation when body/lens/film controls are locked after the first exposure, directing users to develop and load a new roll before changing equipment.

## Current limitations / follow-up work

1. Simulator verification confirms selectors work on a fresh roll: 85mm visibly tightens framing, Graphite changes the preview to monochrome/grainier, and body changes select their default lens and alter the viewfinder coverage guide. Aperture changes render through the depth-of-field stage; changing f/2 to f/16 with exposure compensation produced a measurable image difference, though the preview blur appeared subtle. The portrait-oriented layout remains fitted in Simulator. After one exposure, gear locks and the explanation is visible. UI interactions responded promptly. The Simulator's synthetic preview is static; live-frame rotation and camera capture still need iPhone verification. Earlier device interaction reported a crash with SpringBoard visible.
2. Xcode builds successfully; the runtime shader rendered with Metal available. A 35mm-versus-85mm render comparison showed substantial pixel differences. Preview uses processed 480-pixel frames at up to 24 fps. An 8-second Time Profiler run on the idle Simulator captured only 16 ms of app CPU activity, so it did not characterize live camera performance.
3. Aperture DoF/bokeh now consumes synchronized live and captured depth when the camera delivers it; missing or invalid maps use a flat focus-plane fallback. Simulator verification shows starburst rays at f/16, but they are uneven and discontinuous; refine the diffraction kernel and verify on iPhone. Slow-shutter multi-frame accumulation and gyro blur are enabled only for live camera preview; the Simulator provides no live camera frames or motion data, so verify their appearance and cadence on iPhone. Selecting 1s without adjusting aperture or ISO intentionally overexposes the Simulator preview by about 8.8 stops.
4. Simulator interaction verified Manual focus and its distance slider (2.0m to 12.0m and back to 2.1m); the preview remained live and changed subtly without a crash. Verify physical lens locking, depth-map delivery/orientation, and visible bokeh on a depth-capable iPhone. Manual focus controls are disabled when custom lens-position locking is unsupported.
5. Shutter and film-advance sounds are synthesized in-app with distinct profiles for the cloth, focal-plane, and leaf bodies. Verify real-device loudness, texture, silent-mode behavior, sound-session interaction, and haptic timing on iPhone; simulator UI checks cannot validate acoustic quality.
6. Developed and latent rolls are still held in memory; Photos export is available, but relaunch-safe roll persistence, full-resolution originals, metadata, and sharing remain to do.
7. Same-exposure runtime render comparisons showed pixel differences for both supplied motion vectors and temporal scene accumulation. Simulator interaction confirmed the 1s shutter selector, stable viewfinder layout, and no crash; the static synthetic scene cannot validate live multi-frame blur. The Debug Lab opens, its switches work, and toggling the Lens effects master changed 58,629 preview pixels (maximum channel delta 60), though the visual difference was subtle. A Simulator flow filled 24 frames, developed the roll, opened the contact sheet, granted add-only Photos access, and saved the scans. That interaction exposed a literal frame-count interpolation in the success message; the source was corrected and the final build passed, but the corrected message was not rechecked on-device. Tests were skipped as requested. The earlier HalideRollTests host/link issue remains unresolved: `RunAllTests` failed while linking with undefined symbols for MyApp module types/functions, before assertions ran.
8. Validate RAW availability, camera permission flow, exposure controls, depth delivery, portrait/landscape live and captured image orientation, 36-frame memory use, and lens effect quality on iPhone hardware.

## Relevant files

- `MyApp/ContentView.swift`: camera screen, selectors, exposure controls, roll transport, and developed gallery.
- `MyApp/Camera/CameraController.swift`: AVFoundation camera session and capture handling.
- `MyApp/Camera/CameraSoundPlayer.swift`: generated shutter and film-advance audio samples.
- `MyApp/Models/CaptureSettings.swift`: exposure/effect settings and in-memory roll/frame models.
- `MyApp/Pipeline/MetalFilmPipeline.swift`: Metal render and RAW/image decode entry points.
- `MyApp/Pipeline/FilmPipelineSource.swift`: runtime Metal shader source.
- `MyApp/Pipeline/PipelineMath.swift`: deterministic exposure and film/lens math.
- `HalideRollTests/HalideRollTests.swift`: pipeline math tests and roll lifecycle test.
