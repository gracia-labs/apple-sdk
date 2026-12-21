# Gracia visionOS demo (Apple Vision Pro)

A Vision Pro app that renders Gaussian-splat scenes in immersive stereo. Step inside the scene or
float it in passthrough, move and scale it with hand pinches, and play volumetric video with
spatial `.grv` audio.

- **Control window:** open `.ply`, `.guf`, `.sog`, `.mint`, or `.grv` files; enter or exit the
  immersive space; switch Mixed and Full immersion; recenter; and play or scrub video with a live
  splat/FPS/GPU HUD.
- **Immersive space:** a [Compositor Services](https://developer.apple.com/documentation/compositorservices)
  loop draws both eyes in one multiview pass into a 2-slice layered texture while
  [ARKit](https://developer.apple.com/documentation/arkit/worldtrackingprovider) tracks the head.

`GraciaView` and `mac-viewer` are macOS-only, so visionOS drives `GraciaSDK` directly. This app
extends [`README.md`](../README.md#use-the-libraries-directly-ios--visionos) with Compositor
Services and multiview stereo.

## Build and run

Generate the Xcode project from [`project.yml`](project.yml) with XcodeGen:

```sh
brew install xcodegen        # once
cd AVP
xcodegen generate
open GraciaVisionDemo.xcodeproj
```

Set your signing team on `GraciaVisionDemo` and run on a **physical Vision Pro**.

> **Device only.** Compositor Services immersive Metal output and `gracia_sdk.xcframework.zip`
> (`xros-arm64` slice only) require real Vision Pro hardware (`SUPPORTED_PLATFORMS: xros` excludes
> the Simulator).

Compile-check from the command line without code sign:

```sh
xcodebuild -project GraciaVisionDemo.xcodeproj -scheme GraciaVisionDemo \
  -destination 'generic/platform=visionOS' CODE_SIGNING_ALLOWED=NO build
```

## Load a scene

No sample scene is bundled. AirDrop or copy a `.ply`, `.guf`, `.sog`, `.mint`, or `.grv` file to
the Vision Pro, tap **Open** in the control window to import it into the app container, then tap
**Enter Immersive Space**.

## Controls

Move and scale the scene directly with hand pinches:

| Gesture | Action |
| --- | --- |
| One-hand pinch and drag | Move the scene |
| Two-hand pinch | Scale and rotate |

Control window:

| Control | Action |
| --- | --- |
| **Enter / Exit Immersive Space** | Open or close the stereo player |
| **Immersion** | **Mixed** (passthrough background) or **Full** (opaque black background) |
| **Recenter in front of me** | Place the scene in front of your current gaze (or at the `.grv` VR viewpoint) |
| **Play / scrub** | Volumetric video (`.mint`, `.grv`) playback |

## Layout

| File | Role |
| --- | --- |
| [`GraciaVisionApp.swift`](Sources/App/GraciaVisionApp.swift) | `@main` app with `AVAudioSession` `.playback`, `WindowGroup` panel, and `ImmersiveSpace` `CompositorLayer` |
| [`ControlPanelView.swift`](Sources/App/ControlPanelView.swift) | Window UI: file import, immersive toggle, immersion style, playback bar, and HUD |
| [`AppModel.swift`](Sources/App/AppModel.swift) | `@Observable` window state that pushes commands to `RenderLink` |
| [`RenderLink.swift`](Sources/Immersive/RenderLink.swift) | Lock-guarded mailbox between the main actor and render thread |
| [`SpatialGestureController.swift`](Sources/Immersive/SpatialGestureController.swift) | Maps `layerRenderer.onSpatialEvent` pinches to the scene model matrix |
| [`Placement.swift`](Sources/Immersive/Placement.swift) | Initial placement and Recenter: uses `vrPlacement(viewpoint:head:)` when a `.grv` states a VR viewpoint, else sizes and places in front of the head |
| [`LayerConfiguration.swift`](Sources/Immersive/LayerConfiguration.swift) | Picks `.rgba8Unorm_srgb`, `.depth32Float`, foveation, and `.layered` layout |
| [`ImmersiveRenderer.swift`](Sources/Immersive/ImmersiveRenderer.swift) | Render loop: `SplatsRenderer(vr: true)`, `StereoMode.multiview` amplification, `.grv` spatial audio (`setListener` + `setSpeed`), placement, and playback |

### Stereo camera math

Each frame, for each eye `i` of the drawable:

```swift
let projection    = drawable.computeProjection(convention: .rightUpBack, viewIndex: i)
let cameraToWorld = deviceAnchor.originFromAnchorTransform * drawable.views[i].transform
views.append(RenderView(projection: projection, cameraToWorld: cameraToWorld))
```

These match `GraciaSDK` conventions directly:

- **`.rightUpBack`** (right-handed, `+Y` up, `+Z` toward viewer) matches the Gracia camera basis.
  `computeProjection` produces reverse-Z Metal clip depth (near 1, far 0), which matches
  `.splats(format: .d32Float, reverseZ: true)` (compare `.greater`, clear depth `0`).
- **`originFromAnchorTransform`** (device-to-world) left-multiplies `views[i].transform`
  (eye-to-device) to give eye-to-world, which the SDK inverts to the view matrix.
- Move the scene in the world with `scene.setTransform(_:)`, never with `cameraToWorld`.

Both eyes draw in one pass with `StereoMode.multiview`: `render(views: [left, right])` returns one
vertex-amplified draw call (`frame.color.mono`) for the 2-slice layered texture
(`renderTargetArrayLength = 2`). Configure viewports and vertex amplification on the encoder before
`execute(into:)`:

```swift
encoder.setViewports([viewport, viewport])
encoder.setVertexAmplificationCount(2, viewMappings: [
    .init(viewportArrayIndexOffset: 0, renderTargetArrayIndexOffset: 0),
    .init(viewportArrayIndexOffset: 1, renderTargetArrayIndexOffset: 1),
])
```

Depth writes in the same color pass (`.splats(format: .d32Float, reverseZ: true)`) so the
compositor can reproject frames.

## Notes

- **Hand input:** `layerRenderer.onSpatialEvent` delivers indirect pinches without
  `HandTrackingProvider` permission. No world anchor is saved, so relocalization can shift the
  scene until you tap Recenter.
- **Foveation:** The layered pass attaches `drawable.rasterizationRateMaps.first` where supported.
  Clip-space geometry warps through the rate map, while `SplatsRenderer.render` sizes splats for
  uniform density (no rate map parameter).
- **Audio:** `.grv` spatial audio plays automatically through `GraciaContext` (`audio: .device`,
  `AVAudioSession` `.playback`, head listener pose). `.mint` MP3 bytes (`Scene.audioData`) are not
  wired to an `AVAudioPlayer`.
- **Immersion clear alpha:** **Mixed** clears color alpha to `0` for passthrough; **Full** clears
  to opaque black. Premultiplied splats blend over both.
