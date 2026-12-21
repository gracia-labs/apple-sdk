# AGENTS.md

This file guides coding agents that set up and integrate the Gracia Apple SDK.
[`README.md`](README.md) is the API overview, and public Swift doc comments are the full API.
Follow this path first to avoid Metal lifetime, coordinate, and metadata traps.

> Write docs in Simplified Technical English (ASD-STE100): short active sentences, present tense,
> no `-ing` verbs, no contractions, and no `e.g.`, `via`, or `per`.

## 1. Pick the product

| To build | Depend on | Notes |
| --- | --- | --- |
| macOS viewer (fastest) | `GraciaView` | Pulls in `GraciaSDK` and `GraciaCamera` |
| RealityKit integration with depth occlusion | `GraciaRealityKit` | Pulls in `GraciaSDK`; macOS, iOS, visionOS |
| iOS / visionOS or custom Metal renderer | `GraciaSDK` + `GraciaCamera` | No AppKit, UIKit, or MetalKit dependency |

`GraciaView` and `mac-viewer` are macOS-only (`#if os(macOS)`). Do not import `GraciaView` on iOS
or visionOS.

## 2. Install with Swift Package Manager

Requirements: Swift 6, Apple silicon / physical devices (macOS 14+, iOS 16.4+, visionOS 26+). The
bundled `gracia_sdk.xcframework.zip` holds `macos-arm64`, `ios-arm64`, and `xros-arm64` static
libraries (no simulator or x86_64 slices). Each slice links statically with its own C++ runtime:
add no CocoaPods, no build script, and no framework embed/sign step.

```swift
// Package.swift
dependencies: [
    .package(url: "https://github.com/gracia-labs/apple-sdk.git", branch: "main"),
],
targets: [
    .executableTarget(
        name: "MyApp",
        dependencies: [
            .product(name: "GraciaView", package: "apple-sdk"),
            // Or: .product(name: "GraciaSDK", package: "apple-sdk"),
            //     .product(name: "GraciaCamera", package: "apple-sdk"),
            // Or: .product(name: "GraciaRealityKit", package: "apple-sdk"),
        ]
    ),
]
```

In SwiftPM, remote URL dependencies use the repo basename `"apple-sdk"` as the package identity;
local `.package(path: ...)` references use the manifest name `"gracia-sdk"` (or directory name).

```sh
swift build
swift test
swift run mac-viewer scene.mint --screenshot out.png --frames 20   # headless PNG check
```

## 3. macOS: `SplatsSceneView`

```swift
let view = try SplatsSceneView(device: MTLCreateSystemDefaultDevice()!)
view.onError = { print("gracia: \($0)") }
window.contentView = view
try view.load(urls: [url])
```

`SplatsSceneView` (subclass of `GraciaMetalView`) owns the renderer, camera, input, playback,
audio, and frame pace. Do not add a `CADisplayLink`, render loop, or `MTKViewDelegate`. A static
scene stays idle until input or `requestFrame()`. Wire `onSceneLoaded`, `onError`, `onStatus`, and
`onCommandKey`.

## 4. iOS, visionOS, and custom Metal loops

See [`README.md`](README.md#use-the-libraries-directly-ios--visionos) for the frame call sequence,
and the worked apps in [`iOS/README.md`](iOS/README.md) (2D and AR),
[`AVP/README.md`](AVP/README.md) (Compositor Services multiview stereo), and
[`RealityKit/README.md`](RealityKit/README.md) (RealityKit depth occlusion). Five mistakes cause
most errors:

1. Configure drawables from `SplatsPassDescriptor.viewer`, not by hand. The default `MTKView` color
   format is wrong, and depth format plus clear depth must match the projection.
2. Set `camera.reverseZ = pass.usesReverseZ`, or the scene renders empty or inside-out.
3. Call `renderer.render(...)` with no render encoder open. Create the encoder afterward with
   `renderer.makeRenderCommandEncoder(cb, descriptor: desc, pass: pass)`.
4. Call `scene.pump()` on every frame (even while paused), or nothing decodes.
5. Hold each `Frame` until its `MTLCommandBuffer` completes. Early release causes a use-after-free
   crash on a Metal thread.

## 5. Lifetime, metadata, portal, and audio rules

- **GPU lifetime (Metal completion crashes):**
  1. Never release a `Scene` or `SplatsRenderer` while any `Frame` that uses it is in flight.
  2. Keep at most three frames in flight.
  3. To replace content: drain in-flight frames, call `context.waitUntilIdle()`, release all held
     `Frame` values, then swap scenes and rebuild renderers.
  4. Release held `Frame` values on teardown too (`SplatsSceneView` does this in `isolated deinit`).
  5. In a `GraciaMetalView` subclass, call `withDrainedFrames` only from `beforeFrame()`. A call
     inside `render(...)` deadlocks because `render(...)` holds a semaphore permit.
- **Late metadata:** Streams and `.grv` files report `duration == 0`, empty `boundingBox`, and a
  placeholder `splatsBudget` until metadata lands. Drive the render loop from `scene.isVideo` (or
  `group.hasVideo`), never from `duration > 0`. Watch `isSettled`, then rebuild the renderer and
  reframe the camera.
- **Viewpoints, pivot, and portals:** Keep the `Scene` pose override when late metadata arrives.
  After settle on a single `.grv`, read `viewpoints`, `pivot`,
  and `portalBBox`. On a screen, start at `viewpoints.display` with `camera.place(eye:orientation:)`
  at 60 degrees vertical FOV; on a headset, compute the scene transform with
  `vrPlacement(viewpoint:head:)`. Each frame on a portal scene, pass `scene.portalFollow` to
  `camera.follow(_:)`.
- **No MSAA for splats:** Gaussian splats are antialiased on their own and need no antialiasing in any form. Keep `sampleCount` at `1` on splat render targets unless regular scene geometry requires MSAA.
- **Audio:** `GraciaContext` defaults to `audio: .device` (or `.none` / `.host(sampleRate:channels:)`
  with `readAudio(into:frameCount:)`). On iOS and visionOS, configure `AVAudioSession` (for example
  `.playback`). Set `scene.setSpeed(moves ? speed : 0)` and `context.setListener(cameraToWorld:)`
  every frame; `.grv` audio plays only at speeds `0.5` to `2.0`. `.mint` MP3 bytes live in
  `scene.audioData`.

## 6. Looks broken, but is not

- **`visibleSplatsCount` is 0** -> Call `renderer.setFlag("splats_count_readback", true)`.
- **Scene lies on its side** -> Set `view.setSceneTransform(_:)` or `scene.setTransform(_:)`.
- **Scene looks small and far** -> Frame with `adaptiveBBox` (or `portalBBox`), not raw `boundingBox`.
- **`GraciaContext` init fails** -> Detach Xcode GPU frame capture (`MTL_CAPTURE_ENABLED`).
- **Nothing draws on macOS** -> Static scenes draw on demand; call `requestFrame()`.
- **`.mint` or `.grv` starts blank** -> It buffers; inspect `SceneStatus.isBuffering` or `Frame.buffering`.
- **Stream or `.grv` stays empty with `duration == 0`** -> Call `pump()` every frame, wait for
  `isSettled`, then rebuild and reframe.
- **`.grv` settles and draws nothing** -> Read `scene.status`: `.headHash` requires its head
  (auto-loaded from `<file>.head` for local files, or passed in `head:`); `.unsupported` requires a
  newer SDK; `.failed` is unplayable.
- **`.grv` URL fails to open** -> Call `Scene(grvURL:context:head:)`. `Scene(streamURL:context:token:)`
  opens `.mint` streams only; URLs never dispatch by filename suffix.
- **iOS or visionOS build fails for Simulator** -> The xcframework has device slices only; build
  for a physical device or `-destination 'generic/platform=iOS'` / `'generic/platform=visionOS'`.

## 7. Verify a change

```sh
swift test
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 swift run mac-viewer scene.mint --screenshot out.png
```

Read `out.png` back to verify pixels. Test both layouts: `a.mint b.sog` (mix) and
`a.mint b.mint --split`. Do not attach a GPU frame debugger during context creation.

---

## Maintain this package

- **Layer boundary:** `GraciaSDK` and `GraciaCamera` must never import AppKit, UIKit, or MetalKit.
  Verify with `strings .build/debug/GraciaSDK.swiftmodule | grep -E '^(AppKit|UIKit|MetalKit)$'`
  (must be empty) and `xcodebuild -scheme GraciaCamera -destination 'generic/platform=iOS' build`.
- **Scene swaps:** Keep `SplatsSceneView.swapContent` order: drain, `waitUntilIdle`, release
  `Frame`s, rebuild. Stress-test with `--reload <scene> --screenshot out.png` 15 times (zero errors).
- **Frame pace:** A static scene draws about 2 frames in 4 s; video and streams run at display rate.
  Leave `preferredFramesPerSecond` unset for 60 fps default, and measure with unbuffered stderr.
- **Tests:** `swift test` runs 79 `@Test` functions (83 cases) across 10 suites. Both `Live SDK`
  (`.serialized`) and `GraciaRealityKit` run on the Metal GPU and skip cleanly without Metal.
- **Camera:** Match keys by physical `KeyCode`, never character. Fly speed scales with scene radius;
  `GraciaMetalView.maxFrameTime` (0.25 s) caps post-idle `dt`.
