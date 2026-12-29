# Halide Roll — Implementation Plan for Initial Release (1.0)

Prepared 2026-12-29 against `Shadezs/35mmiosapp`, branch `main`, commit `8954613`.
Basis: a full read of all 20 tracked files (2,888 lines of Swift, JSON, and project configuration).
Nothing in this plan was compiled or run. The review environment is Linux and has no Xcode; every
statement about build or runtime behaviour is derived from reading the source and from
`IMPLEMENTATION_STATUS.md`, and is marked where it remains to be confirmed on a Mac.

---

## 1. Assessment of the current state

### 1.1 What exists

| Area | State |
| --- | --- |
| App shell | Single SwiftUI screen (`ContentView.swift`, 500 lines): viewfinder, gear menus, exposure menus, roll transport, developed gallery. |
| Camera | `CameraController.swift`: AVFoundation session, Bayer RAW plus depth request, manual exposure and focus, Simulator fallback. |
| Pipeline | `MetalFilmPipeline.swift` plus a runtime-compiled compute kernel (`filmStage1Develop`), with a CPU fallback. |
| Math | `PipelineMath.swift`: 24 pure functions covering exposure, reciprocity, H&D curve, scan, grain, halation, lens, depth of field. |
| Catalogue | 3 camera bodies, 4 lenses, 4 film stocks (2 colour negative, 1 slide, 1 monochrome) in JSON. |
| Tests | 12 Swift Testing cases in `HalideRollTests.swift`, all on catalogue loading and pipeline math. |

### 1.2 Defects found by inspection

**B1. The pushed source does not contain the roll model.** `ContentView.swift` uses `FilmRoll`,
`RollLength`, `LatentFilmFrame`, and `DevelopedFilmFrame`. None of the four types is declared in
any tracked file. `IMPLEMENTATION_STATUS.md` places them in `MyApp/Models/CaptureSettings.swift`;
that file contains only `ExposureScale`, `CameraSettings`, and `EffectToggles`. The repository at
`8954613` therefore cannot compile. The same status file reports a successful Simulator build, so
the most probable explanation is that the Mac working copy holds changes that were never
committed. This must be confirmed on the Mac before any other work.

**B2. The status document does not match the repository in two further places.** It states the
default shutter was changed to 1/500 s; `CameraSettings` still declares 1/125 s. It states a roll
lifecycle test was added; no such test exists in `HalideRollTests.swift`. Both are consistent
with B1.

**B3. Launch crash on Simulator, cause unknown.** Recorded in the status file, without a stack.
Two candidates are visible in the source and should be checked first:
- `GearCatalog.camera(id:)`, `lens(id:)`, `film(id:)` and three computed properties in
  `GearSelectionSection` fall back to index `[0]`. If any JSON file is absent from the bundle or
  fails to decode, the array is empty and the app traps. In Debug the `assertionFailure` in
  `decodeJSON` traps earlier still.
- The target sets `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`. `CameraController` is therefore
  main-actor isolated, yet it calls `configureSessionIfNeeded()` and writes `activeContinuation`,
  `pendingRawData`, and related properties from `sessionQueue`. This does not explain a Simulator
  crash, because the Simulator path returns before the queue is used, but it is a probable
  crash or data race on a physical device.

**B4. The test target does not link.** Recorded in the status file: undefined symbols for `MyApp`
module types. The project sets `ENABLE_TESTABILITY` for Debug only while the project default
configuration is Release; that mismatch is the first thing to check.

**B5. The light meter measures the user's own settings.** `captureOutput` derives `meteredEV100`
from `device.exposureDuration`, `device.iso`, and `device.lensAperture`. The app has already put
the device into custom exposure mode with the user's shutter and ISO, so the "metered" value
echoes the selection. The exposure offset then reflects only the gap between the simulated
aperture and the fixed hardware aperture, plus clamping. Exposure is also applied twice: once by
the sensor, once as software gain. The meter and the exposure model need one coherent design
(section 3, Phase 2).

**B6. Capture continuation can hang or be overwritten.** `captureLatentFrame` stores one
continuation. A second call before the first completes replaces it, and the first never resumes.
`didFinishProcessingPhoto` returns silently on error. The UI guards against double capture with
`isCapturing`, which masks the problem without removing it.

**B7. Developed output is at most 640 pixels on the long side.** `captureFrame` calls
`decodeLinearScene(maxDimension: 640)`. This is not a shippable photograph resolution.

**B8. Development blocks the main thread.** `developRoll` renders up to 36 frames synchronously
with `waitUntilCompleted()`; `isDeveloping` is set and cleared within the same run-loop turn, so
the "DEVELOPING ROLL" state is never displayed.

**B9. Nothing persists.** The latent roll and the developed gallery are `@State` in memory. A
user who backgrounds the app with 20 exposures on a roll can lose all of them, and developed
photographs cannot be saved, shared, or viewed at full size.

**B10. Most of the advertised film character is not rendered.** The GPU kernel executes: exposure
gain, spectral matrix, reciprocity, H&D curve, crosstalk, scan and inversion, scanner matrix,
warmth, and monochrome conversion. It does not execute: halation, grain, vignetting, distortion,
corner softness, chromatic aberration, flare and bloom, depth of field, starbursts, or motion
blur. Uniforms and flags for all of these are populated and ignored. The CPU fallback omits
crosstalk, reciprocity, scanner matrix, warmth, and monochrome as well, so the two paths produce
different images.

**B11. Declared catalogue behaviour that is not wired.** `whiteBalanceKelvin` is read by no app
code, so Nocturne 800T is not balanced for tungsten in practice. Camera bodies carry
`maxShutter`, `viewfinderCoverage`, and `shutterSignature`; none is read. Selecting a body
changes only the default lens. `settings.clamp(to:)` uses the lens but not the body.

**B12. Repository and project hygiene.**
- No `.gitignore`; `xcuserdata/` is committed.
- `skills/system/run-workflow/SKILL.md` is tooling documentation unrelated to the app.
- No `README`, no licence, and the repository is public.
- Project is named `Untitled Project`, target and module `MyApp`.
- Bundle identifier is `devplaceholder.$(PROJECT_UNIQUE_VALUE:identifier).…`; the test bundle is
  `com.yourcompany.HalideRollTests`. No `DEVELOPMENT_TEAM` is set.
- `IPHONEOS_DEPLOYMENT_TARGET = 27.3`. Only devices on the newest OS can install the app.
- `SUPPORTED_PLATFORMS` includes macOS and visionOS, and `TARGETED_DEVICE_FAMILY = 1,2,7`. The app
  imports UIKit and depends on a rear camera; it is an iPhone app.
- The asset catalogue has an empty accent colour and no app icon.
- `NSMotionUsageDescription` is declared; no CoreMotion code exists. `NSPhotoLibraryAddUsageDescription`
  is declared; no export code exists.
- `latestPreviewFrame`, `resetToAutoExposure`, `recommendedShutterSeconds`, and
  `meterEV100FromLinearScene` are defined and unused.
- The project file is `project.xcproj` in a JSON layout, not the conventional `project.pbxproj`.
  This could not be validated without Xcode.

### 1.3 Product risk

**Name.** An established iOS camera application named "Halide" (Lux Optics) already exists in the
same App Store category. Shipping a camera app called "Halide Roll" carries a rejection risk under
App Review's rules on confusingly similar names and a trademark risk. Registration status was not
verified. The existing sibling project already uses the name "Dusklatch".

---

## 2. Scope of 1.0

**Definition of initial release:** a public App Store release for iPhone, preceded by a TestFlight
beta. The core promise is one loop, done properly: load a roll, shoot it blind, develop it, keep
the photographs.

**In scope**
1. A repository that builds from a clean clone and passes its tests.
2. Crash-free launch and capture on physical iPhones.
3. A correct meter and one coherent exposure model.
4. Rolls that survive relaunch, at full sensor resolution.
5. A render that delivers the film signatures a user can see: curve, colour, halation, grain,
   vignette, plus distortion and chromatic aberration.
6. Separate camera, darkroom, and gallery screens; save to Photos; share.
7. App Store compliance: icon, identifiers, signing, privacy manifest, privacy policy, listing.

**Deferred to 1.1 or later**
- Depth of field and bokeh from depth data, starbursts, lens flare ghosts, motion blur.
- Manual focus UI, push and pull processing UI.
- Effect-toggle debug screen in the shipping build.
- iPad, Mac, and visionOS targets.
- In-app purchase, unless decision D3 says otherwise.
- Catalogue expansion beyond 3 bodies, 4 lenses, 4 films.

Rationale for the deferrals: each requires either depth data that is unavailable on RAW captures
on many devices, or gyroscope integration, or a multi-pass kernel that has not been started. None
is required for the core loop, and each can ship later without a data migration provided
Phase 3 stores the original RAW.

---

## 3. Phases

Each phase lists its exit criteria. A phase is not complete until its criteria are met on the
stated hardware.

### Phase 0 — Repository repair (blocking)

1. On the Mac, run `git status` and commit the missing roll model (B1). If the types were lost,
   reimplement `RollLength`, `LatentFilmFrame`, `DevelopedFilmFrame`, and `FilmRoll` from the
   call sites in `ContentView.swift`, in a new `MyApp/Models/FilmRoll.swift`.
2. Add a `.gitignore` for Xcode; remove `xcuserdata/` and `skills/` from tracking.
3. Rename project, target, and module after decision D1. Set a real bundle identifier and
   `DEVELOPMENT_TEAM`.
4. Restrict to iPhone: `SUPPORTED_PLATFORMS = iphoneos iphonesimulator`,
   `TARGETED_DEVICE_FAMILY = 1`. Lock to portrait for 1.0.
5. Lower the deployment target per decision D2.
6. Remove `NSMotionUsageDescription`. Keep the Photos add-only string; Phase 4 uses it.
7. Delete the four unused members listed in B12, or wire them where a later phase needs them.
8. Correct `IMPLEMENTATION_STATUS.md` so it describes the repository as committed. Add a `README`
   with build instructions.

**Exit:** a fresh clone builds for Simulator with zero errors.

### Phase 1 — Stability and tests

1. Reproduce the launch crash with the debugger attached and capture the stack. Check the two
   candidates in B3 first.
2. Make the catalogue fail safely: `GearCatalog` lookups return optionals or the catalogue
   guarantees non-empty arrays at load, and the UI shows an error state instead of trapping.
3. Fix test linking (B4). Add the roll lifecycle tests the status file describes: capacity
   rejection, latent-until-full, develop-once, new roll resets state.
4. Correct actor isolation in `CameraController` (B3): move session-queue state into a dedicated
   non-main-actor type, or mark that state `nonisolated` behind the serial queue. Enable complete
   concurrency checking and resolve the warnings.
5. Make capture single-flight (B6): reject or queue a second capture while one is pending, resume
   the continuation on every error path, and replace the optional-returning API with a throwing
   one so that failures carry a reason.
6. Inject `CameraController`, `MetalFilmPipeline`, and `GearCatalog` into `ContentView` through
   its initialiser rather than constructing them in `@State` defaults. This is what makes the
   screen testable and previewable.

**Exit:** all tests pass on Simulator; the app launches, captures, and develops a 24-frame roll on
Simulator and on one physical iPhone without a crash.

### Phase 2 — Exposure and capture correctness

1. **Exposure model (B5).** Recommended design: the sensor always captures a correctly exposed
   RAW under automatic exposure, locked at the moment of capture. The meter reading is the
   device's automatic-exposure EV for the scene. The user's aperture, shutter, and ISO never
   drive the sensor; they are compared with the meter and the difference is applied once, as
   linear gain, in the pipeline. This gives a real meter, removes double exposure, keeps RAW noise
   independent of the simulated settings, and makes the simulated aperture meaningful on a
   fixed-aperture phone. The alternative, driving the sensor with the user's shutter and ISO,
   produces authentic motion blur and noise but cannot honour aperture and clips irrecoverably.
2. Display the meter as a needle or plus-and-minus stops against the selection.
3. Clamp the shutter menu to the body's `maxShutter`; draw frame lines from `viewfinderCoverage`
   (B11). This makes body selection consequential at low cost.
4. Apply `whiteBalanceKelvin` at RAW decode so tungsten stock renders as tungsten stock.
5. Carry capture orientation through to the developed image.
6. Verify on hardware: RAW availability on each supported iPhone model, the processed fallback
   path on models without Bayer RAW, and behaviour when camera permission is denied, including a
   link to Settings.

**Exit:** on a physical iPhone, a metered exposure of a grey card renders mid-grey within a
stated tolerance for all four films; one stop over and one stop under render visibly and
monotonically different; tungsten stock under daylight renders blue.

### Phase 3 — Persistence and resolution

1. Write each captured DNG to disk in Application Support at capture time. Keep only a small
   record per frame in memory: file reference, settings, lens, meter reading, orientation,
   timestamp.
2. Persist roll state (film, length, frames, developed flag) so that an in-progress roll survives
   termination. A Codable manifest per roll is sufficient; no new dependency is required.
3. Develop at full resolution (B7). Process one frame at a time, off the main actor, releasing
   textures between frames. Confirm peak memory for a 36-frame roll on the oldest supported
   device.
4. Write developed frames to disk as HEIC or JPEG with metadata (film, lens, exposure). Keep the
   RAW until the user deletes the roll, so that later versions can re-develop with new effects.
5. Move development to an async task with per-frame progress and cancellation safety (B8).
6. Add a storage view or at minimum a per-roll delete, because RAW rolls are large.

**Exit:** force-quit at frame 20 of 36, relaunch, finish and develop the roll; every frame is
present at full resolution; the UI remains responsive and shows progress throughout.

### Phase 4 — Render completeness for 1.0

1. Add to the kernel, in this order: vignette, distortion and chromatic aberration (single-pass,
   cheap), grain (single-pass, seeded per frame), halation (requires a threshold and blur pass,
   so the pipeline becomes multi-pass).
2. Each addition is validated against the existing `PipelineMath` function for the same effect,
   which becomes the reference implementation in tests.
3. Bring the CPU fallback to parity with the GPU path or remove it. Two divergent renderers are a
   defect source (B10). Recommendation: keep it only as the test reference and fail visibly on
   devices without Metal, which do not exist at the chosen deployment target.
4. Add golden-image tests: render the synthetic scene per film and compare with stored references
   within a tolerance.
5. Review all four stocks on real photographs for colour and contrast; adjust JSON parameters.

**Exit:** each of the four films is distinguishable in a blind comparison on the same scene;
golden tests pass; a 36-frame roll develops within a time budget to be set after first
measurement.

### Phase 5 — Product surface

1. Split `ContentView.swift` into three screens: camera, darkroom (rolls awaiting or under
   development), and gallery (developed rolls, contact sheet, full-screen frame).
2. Move roll and capture logic out of the view into an observable model, separating business
   logic from rendering.
3. Save to Photos with add-only authorisation; share sheet; per-frame and whole-roll export.
4. Shutter sound and film-advance haptic; confirmation before discarding an unfinished roll.
5. First-run explanation of the blind-until-developed rule, in one screen.
6. Empty, loading, error, and permission-denied states for every screen.
7. Accessibility: VoiceOver labels on all controls, Dynamic Type, sufficient contrast.
8. App icon and accent colour.

**Exit:** a new user can install, shoot, develop, and save a roll to Photos without guidance.

### Phase 6 — Release engineering

1. Apple Developer Program enrolment, App ID, signing, and an App Store Connect record.
2. Privacy manifest (`PrivacyInfo.xcprivacy`), App Privacy answers, and a hosted privacy policy.
   The app as designed collects no data and has no network code; the answers should say so.
3. Export compliance declaration in Info.plist.
4. Listing: name, subtitle, description, keywords, screenshots for required device sizes, support
   URL, age rating.
5. TestFlight: internal build, then external testers. Test matrix: oldest and newest supported
   iPhone, low storage, permission denied, interruption by a phone call, backgrounding during
   development.
6. Fix findings, then submit for review with notes that explain the delayed-development design,
   because a reviewer who sees no photograph after pressing the shutter may read it as a defect.

**Exit:** build approved and released.

Current App Store Connect requirements (screenshot sizes, SDK minimums, privacy manifest rules)
change yearly and were not re-verified for this plan. Confirm them at the start of Phase 6.

---

## 4. Decisions required

| # | Decision | Recommendation | Reason |
| --- | --- | --- | --- |
| D1 | Product name | Do not ship as "Halide Roll". Use "Dusklatch" or a new name. | Name collision with an existing camera app in the same category (section 1.3). |
| D2 | Minimum iOS version | One major version below the current one, subject to a compile check. | 27.3 excludes every device not on the newest OS. Going lower depends on which newer APIs the code actually needs; this could not be checked without Xcode. |
| D3 | Monetisation in 1.0 | Ship 1.0 free with no purchase; add the lifetime unlock from `Projects/dusklatch/docs/monetisation.md` in 1.1. | Eleven gear items are too few to gate, and StoreKit adds review surface to a first submission. Early users can be grandfathered. |
| D4 | Exposure model | Automatic-exposure RAW plus software exposure (Phase 2, item 1). | Stated in Phase 2. |
| D5 | Relationship to Dusklatch | Treat this repository as the native successor and stop work on the Capacitor iOS shell. | Two iOS codebases for one product double the maintenance. Dusklatch has 8 bodies, 6 lenses, 10 films that can be ported as JSON. |
| D6 | Repository visibility | Make it private before release, or add a licence. | A public repository with no licence is ambiguous, and the pipeline is the product's main asset. |
| D7 | Roll lengths | Keep 24 and 36; add a short 12-frame roll. | A first-time user must shoot 24 frames before seeing any result. A short roll shortens time-to-first-photograph. |

---

## 5. Order and dependencies

```
Phase 0 ─▶ Phase 1 ─▶ Phase 2 ─▶ Phase 3 ─▶ Phase 5 ─▶ Phase 6
                         └──────▶ Phase 4 ──────┘
```

- Phase 0 blocks everything. D1 and D2 are needed inside Phase 0.
- Phase 4 can run in parallel with Phase 3 once Phase 2 fixes the exposure model, because the
  kernel work depends on exposure semantics but not on storage.
- D3 must be settled before Phase 5, since a purchase flow changes the screen structure.
- Apple Developer Program enrolment can take days and should start during Phase 1.

Phases 1 through 6 require a Mac with Xcode and a physical iPhone. This environment can prepare
source changes, JSON, tests, and documents, but cannot build, run, sign, or submit.

Recommended first commit before any refactor: the missing roll model exactly as it exists on the
Mac, so that there is a clean checkpoint of the last known building state.
