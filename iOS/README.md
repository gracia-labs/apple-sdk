# Gracia iOS demo

An iOS app that plays Gaussian-splat scenes in two modes:

- **2D viewer:** a touch-driven `MTKView` with Orbit/Look mode switch, pan, zoom, `.grv` audio, and
  volumetric video controls.
- **AR:** the same scene placed in the real world with ARKit over the live camera feed, with
  environment probe and preset light controls.

`GraciaView` and `mac-viewer` are macOS-only, so iOS drives `GraciaSDK` and `GraciaCamera`
directly. This app is a worked example of
[`README.md`](../README.md#use-the-libraries-directly-ios--visionos) plus ARKit.

## Build and run

Generate the Xcode project from [`project.yml`](project.yml) with XcodeGen:

```sh
brew install xcodegen        # once
cd iOS
xcodegen generate
open GraciaiOSDemo.xcodeproj
```

Set your signing team on the `GraciaiOSDemo` target and run on a **physical iOS device**.

> **Device only.** `gracia_sdk.xcframework.zip` carries an `ios-arm64` slice and no simulator
> slice. Splat render and ARKit require device hardware, so the iOS Simulator cannot build or run
> this app.

Compile-check from the command line without code sign:

```sh
xcodebuild -project GraciaiOSDemo.xcodeproj -scheme GraciaiOSDemo \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

## Load a scene

No sample scene is bundled. AirDrop or copy a `.ply`, `.guf`, `.sog`, `.mint`, or `.grv` file to
the device, then tap **Open** and pick it from Files. To load on launch, bundle a file in the app
target resources.

## Controls

**2D viewer**

| Gesture / control | Action |
| --- | --- |
| One-finger drag | Orbit or look (depends on Orbit/Look toggle) |
| Two-finger drag | Pan |
| Pinch | Zoom |
| Double-tap | Reset camera view |
| Orbit / Look toggle | Switch trackball orbit and free-look |
| Transport bar | Play/pause and scrub (video only) |

**AR** (tap **AR** after a scene loads)

| Gesture / control | Action |
| --- | --- |
| Tap | Place the scene on the hit surface ahead (or 1 m ahead if none) |
| Pinch | Resize |
| One-finger drag | Rotate about the vertical axis |
| Bottom light bar | Pick `Off`, `Probe` (ARKit environment probe), or preset (`Daylight`, `Cloudy`, `Sunset`, `Indoor`, `Shade`, `Night`) |

## Layout

| File | Role |
| --- | --- |
| [`SplatsMetalView.swift`](Sources/Viewer/SplatsMetalView.swift) | 2D `MTKView` render loop (3 frames in flight, drain before swap, late-metadata settle, `.grv` display viewpoint / pivot / portal follow / audio) and touch-to-`CameraInput` bridge |
| [`ARSplatsRenderer.swift`](Sources/AR/ARSplatsRenderer.swift) | Composites splats over the ARKit camera feed (two encoders: splats first, camera background behind with destination-over) |
| [`CameraBackground.swift`](Sources/AR/CameraBackground.swift) + [`Shaders.metal`](Sources/AR/Shaders.metal) | Draws `ARFrame.capturedImage` (bi-planar YCbCr) as a full-screen quad |
| [`EnvironmentSH.swift`](Sources/AR/EnvironmentSH.swift) | Projects `AREnvironmentProbeAnchor.environmentTexture` cube map into SH-L1 light coefficients |
| [`ARSplatsViewController.swift`](Sources/AR/ARSplatsViewController.swift) | `ARSession`, `CADisplayLink` loop, tap/pinch/drag placement, and bottom light preset bar |

### AR camera math

ARKit `projectionMatrix(for:viewportSize:zNear:zFar:)` uses right-handed `[0, 1]` depth (near 0,
far 1), so the AR splat pass uses non-reverse-Z:

```swift
SplatsPassDescriptor(colorFormat: .rgba8Unorm, depth: .splats(format: .d16Unorm, reverseZ: false))
```

Pass the same interface orientation `o` to projection, view matrix, and `displayTransform`:

```swift
let view = RenderView(
    projection:    frame.camera.projectionMatrix(for: o, viewportSize: vp, zNear: 0.05, zFar: 1000),
    cameraToWorld: frame.camera.viewMatrix(for: o).inverse)
```

`GraciaSDK` inverts `cameraToWorld` back to `viewMatrix(for: o)`. Move the scene in the world with
`scene.setTransform(_:)`, never with `cameraToWorld`.

### Environment light

Rear-camera ARKit sessions provide an `AREnvironmentProbeAnchor.environmentTexture` cube map when
`environmentTexturing = .automatic`. [`EnvironmentSH.swift`](Sources/AR/EnvironmentSH.swift)
samples the cube map into a small equirectangular image and integrates four SH-L1 coefficients
(three.js `SphericalHarmonics3` basis order `[DC, y, z, x]`, normalized by `4pi / totalWeight`),
evaluated directly in world space and passed to `scene.setEnvironmentSH(_:)`.

Light starts **Off** by default. Select **Probe** once an ARKit probe appears (after 1 to 2 s), or
select any fixed preset (`Daylight`, `Cloudy`, `Sunset`, `Indoor`, `Shade`, `Night`).
`normalizeEnvSH1` in [`ARSplatsRenderer.swift`](Sources/AR/ARSplatsRenderer.swift) peak-normalizes
DC to `1 / SH_C0` (~3.545) and scales SH1 by `environmentContrast` (default `0.5`).

## Notes

- The app locks to portrait to keep AR orientation math to one case.
- AR placement stores a fixed world matrix (no `ARAnchor`), so relocalization can shift the scene.
- The app configures `AVAudioSession` to `.playback` so `.grv` audio plays in both modes.
- 2D viewer and AR mode create separate `GraciaContext` and `Scene` instances because a `Scene`
  belongs to the context that created it.
