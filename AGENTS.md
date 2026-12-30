# AGENTS.md

This file guides coding agents that set up and integrate the Gracia Apple SDK.
[`README.md`](README.md) is the API overview, [`MIGRATION-v1.md`](MIGRATION-v1.md) lists all
breaking changes from `main`, and public Swift doc comments are the full API. Follow this path
first to avoid Metal lifetime, coordinate, and metadata traps.

> Write docs in Simplified Technical English (ASD-STE100): short active sentences, present tense,
> no `-ing` verbs, no contractions, and no `e.g.`, `via`, or `per`.

## 1. Pick the product

| To build | Depend on | Notes |
| --- | --- | --- |
| macOS or iOS viewer (fastest) | `GraciaView` | Pulls in `GraciaSDK`; macOS and iOS |
| RealityKit integration with depth occlusion | `GraciaRealityKit` | Pulls in `GraciaSDK`; macOS, iOS, visionOS |
| visionOS or custom Metal renderer | `GraciaSDK` | Includes `SceneCamera`, `FrameRing`, `PlaybackClock`; no UI framework |

`GraciaView` runs on macOS and iOS (`#if os(macOS) || os(iOS)`). Do not import `GraciaView` on
visionOS. `mac-viewer` is macOS-only.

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

## 3. macOS and iOS: `SplatsSceneView`

```swift
let view = try SplatsSceneView(device: MTLCreateSystemDefaultDevice()!)
view.onError = { print("gracia: \($0)") }
window.contentView = view
try view.load(urls: [url])
```

`SplatsSceneView` owns the renderer, camera, input, playback (`PlaybackClock`), ring (`FrameRing`),
audio, and frame pace. Do not add a `CADisplayLink`, render loop, or `MTKViewDelegate`. A 3DGS
scene stays idle after settle until input or `requestFrame()`. Wire `onSceneLoaded`, `onError`,
`onStatus` (`PlayerStatus`), and on macOS `onCommandKey`.

## 4. visionOS and custom Metal loops

See [`README.md`](README.md#use-the-libraries-directly-visionos-or-custom-metal) for the frame call
sequence, and the worked apps in [`iOS/README.md`](iOS/README.md) (2D and AR),
[`AVP/README.md`](AVP/README.md) (Compositor Services multiview stereo), and
[`RealityKit/README.md`](RealityKit/README.md) (RealityKit depth occlusion). Five mistakes cause
most errors:

1. Configure drawables from `SplatsPassDescriptor.viewer`, not by hand. The default `MTKView` color
   format is wrong, and depth format plus clear depth must match the projection.
2. Set `camera.reverseZ = pass.usesReverseZ`, or the scene renders empty or inside-out.
3. Call `renderer.render(...)` with no render encoder open. Create the encoder afterward with
   `renderer.makeRenderCommandEncoder(cb, descriptor: desc, pass: pass)`.
4. Call `scene.pump()` (or `PlaybackClock.advance`) on every frame, even for 3DGS and while paused,
   or nothing loads or decodes.
5. Hold each `Frame` until its `MTLCommandBuffer` completes (`FrameRing` handles this). Early
   release causes a use-after-free crash on a Metal thread.

## 5. Lifetime, metadata, portal, and audio rules

- **GPU lifetime (Metal completion crashes):**
  1. Never release a `Scene` or `SplatsRenderer` while any `Frame` that uses it is in flight.
  2. Keep at most three frames in flight (`FrameRing()` defaults to 3).
  3. To replace content: call `ring.drain(context: context) { ... }`, which waits for all permits,
     calls `context.waitUntilIdle()`, releases held `Frame` values, then swaps scenes.
  4. Drain on teardown too (`SplatsSceneView` does this in `isolated deinit`).
  5. Never call `ring.drain` while the active render frame holds a permit.
- **Late metadata and async 3DGS load:** 3DGS files load asynchronously, and 4DGS files and streams
  report `duration == 0` and an empty `boundingBox` until metadata lands. Drive playback UI from
  `scene.isDynamic` (or `group.hasDynamic`), never from `duration > 0`. Keep pumping until
  `isSettled` flips true, then reframe the camera. The renderer sizes its GPU splat capacity
  automatically and needs no rebuild on settle.
- **Viewpoints, pivot, and portals:** Keep the `Scene` pose override when late metadata arrives.
  After settle on a single `.grv`, read `viewpoints`, `pivot`, and `portalBBox`. On a screen, start
  at `viewpoints.display` with `camera.place(eye:orientation:)` at 60 degrees vertical FOV; on a
  headset, compute the scene transform with `vrPlacement(viewpoint:head:)`. Each frame on a portal
  scene, pass `scene.portalFollow` to `camera.follow(_:)`.
- **No MSAA for splats:** Gaussian splats are antialiased on their own and need no antialiasing in
  any form. Keep `sampleCount` at `1` on splat render targets unless regular scene geometry
  requires MSAA.
- **Audio:** `GraciaContext` defaults to `audio: .device` (or `.none` / `.host(sampleRate:channels:)`
  with `readAudio(into:frameCount:)`). On iOS and visionOS, configure `AVAudioSession` (for example
  `.playback`). Set `scene.setSpeed(moves ? speed : 0)` and `context.setListener(cameraToWorld:)`
  every frame; `.grv` audio plays only at speeds `0.5` to `2.0`.

## 6. Looks broken, but is not

- **Scene lies on its side** -> Set `view.setSceneTransform(_:)` or `scene.setTransform(_:)`.
- **Scene looks small and far** -> Frame with `adaptiveBBox` (or `portalBBox`), not raw `boundingBox`.
- **`GraciaContext` init fails** -> Detach Xcode GPU frame capture (`MTL_CAPTURE_ENABLED`).
- **Nothing draws on macOS** -> 3DGS scenes draw on demand after settle; call `requestFrame()`.
- **`.mint` or `.grv` starts blank** -> It buffers; inspect `PlayerStatus.isBuffering` or `Frame.buffering`.
- **Scene stays empty with `duration == 0`** -> Call `pump()` every frame, wait for `isSettled`,
  then reframe.
- **Scene settles and draws nothing** -> Read `scene.status`: `.unsupported` requires a newer SDK;
  `.failed` is unplayable.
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

- **Layer boundary:** `GraciaSDK` must never import AppKit, UIKit, or MetalKit. Verify with
  `strings .build/debug/GraciaSDK.swiftmodule | grep -E '^(AppKit|UIKit|MetalKit)$'` (must be
  empty) and `xcodebuild -scheme GraciaSDK -destination 'generic/platform=iOS' build`.
- **Scene swaps:** Keep `FrameRing.drain` order: acquire all permits, `waitUntilIdle`, release
  `Frame`s, swap scenes. Stress-test with `--reload <scene> --screenshot out.png` 15 times (zero
  errors).
- **Frame pace:** A settled 3DGS scene draws on demand; 4DGS and streams run at display rate.
  Leave `preferredFramesPerSecond` unset for 60 fps default, and measure with unbuffered stderr.
- **Tests:** `swift test` covers `GraciaSDKTests` (including `CameraTests` and `Live SDK`
  `.serialized`), `GraciaRealityKitTests`, and `GraciaViewTests`. GPU suites skip cleanly without
  Metal.
- **Camera:** Match macOS keys by physical `KeyCode` (`GraciaView`), never character. Fly speed
  scales with scene radius; `SplatsSceneView.maxFrameTime` (0.25 s) caps post-idle `dt`.
