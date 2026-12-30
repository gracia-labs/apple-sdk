# Gracia SDK for Apple platforms

Render Gaussian-splat scenes (3DGS and 4DGS) in Swift with Metal.

For coding agents that set up this SDK in an application, start with [`AGENTS.md`](AGENTS.md).
To upgrade from `main` to v1, read [`MIGRATION-v1.md`](MIGRATION-v1.md).

```swift
let view = try SplatsSceneView(device: device)   // macOS and iOS
try view.load(urls: [sceneURL])
window.contentView = view
```

Orbit, pan, fly, zoom, 4DGS playback, audio, and drag-and-drop are built into `SplatsSceneView`.

## Products

| Product | Platforms | Role |
| --- | --- | --- |
| `GraciaSDK` | macOS · iOS · visionOS | Scene loader, Metal renderer, camera and input, `FrameRing`, `PlaybackClock`, audio mixer, and depth resolver (`Foundation`, `Metal`, `simd`) |
| `GraciaView` | macOS · iOS | Drop-in `MTKView` (`SplatsSceneView`, `PlayerStatus`; AppKit or UIKit + MetalKit) |
| `GraciaRealityKit` | macOS · iOS · visionOS | RealityKit bridge (`GraciaRealityBridge`, `GraciaARViewPostProcess`) with direct splat-pass depth and compute composite; see [`RealityKit/README.md`](RealityKit/README.md) |
| `mac-viewer` | macOS | Demo executable: `swift run mac-viewer scene.mint` |

`GraciaSDK` uses no UI framework. On visionOS or a custom Metal loop, drive `GraciaSDK` directly or
use `GraciaRealityKit`.

**Formats:** `.ply`, `.guf`, `.sog` (3DGS), `.mint`, `.grv` (4DGS).
**Requires:** macOS 14 · iOS 16.4 · visionOS 26, Swift 6, Apple silicon or physical iOS / Vision Pro
device.

## Install

Add the package to `Package.swift` and depend on `GraciaView` (macOS or iOS), `GraciaRealityKit`
(RealityKit), or `GraciaSDK` (visionOS or custom Metal loop):

```swift
dependencies: [
    .package(url: "https://github.com/gracia-labs/apple-sdk.git", branch: "main"),
],
targets: [
    .executableTarget(
        name: "MyApp",
        dependencies: [
            .product(name: "GraciaView", package: "apple-sdk"),
        ]
    ),
]
```

Remote URL dependencies use `"apple-sdk"` as the SwiftPM package identity; local path dependencies
use `"gracia-sdk"` (the manifest name).

`gracia_sdk.xcframework.zip` ships inside this repository with static libraries for `macos-arm64`,
`ios-arm64`, and `xros-arm64` (no simulator or x86_64 slices). Each slice links statically with its
own C++ runtime, so your app ships, embeds, and signs no extra framework.

```sh
swift run mac-viewer a.mint b.mint --split          # side by side
swift run mac-viewer --stream https://.../s.mint --token abc123
swift run mac-viewer --stream https://.../scene.grv
swift run mac-viewer --help                         # all flags
```

## Demo content

Download sample scenes at **https://docs.gracia.ai/demo-data**.

Play a scene in four ways:

| Source | How | Call |
| --- | --- | --- |
| **Local file** | Open `.ply`, `.guf`, `.sog`, `.mint`, or `.grv` from disk | `view.load(urls: [url])` |
| **Direct `.mint` URL** | Stream a `.mint` from any static HTTP(S) host | `view.load(streamURL: urlString)` |
| **Gracia `.mint` stream** | Stream through Gracia infrastructure with a token | `view.load(streamURL: urlString, token: t)` |
| **`.grv` stream** | Stream a `.grv` from any HTTP(S) range host | `view.load(streamURL: urlString)` |

`streamURL` takes a `String` value and detects `.grv` or `.mint` automatically. In `mac-viewer`,
pass positional paths, `--stream <url>`, or `--stream <url> --token <t>`.

Demo 4DGS files are for demonstration and evaluation only, not redistribution or publication. See
[CONTENT-LICENSE](CONTENT-LICENSE). For custom 4DGS content, write to support@gracia.ai.

## Use the view (macOS and iOS)

`SplatsSceneView` (an `MTKView` subclass) owns the renderer, camera, playback, input, audio, and
frame pace. Do not add a draw loop. A 3DGS scene renders on demand once it settles. A 4DGS scene or
stream renders continuously and pauses while the window is not key on macOS.

```swift
try view.load(urls: urls, layout: .split)      // or load(streamURL:token:) / load(_ source:)
try view.toggleLayout()                        // .mix <-> .split (macOS)
view.isPlaying = true; view.playbackSpeed = 1.5
view.seek(to: 2.5)                             // works while paused
view.onStatus = { s in hud.stringValue = "\(Int(s.fps)) fps · \(s.visibleSplats) splats" }
view.snapshot(to: pngURL, afterFrames: 20) { _ in }   // macOS
```

The camera frames the scene box (or `portalBBox` on a single portal `.grv`). When a `.grv` states a
display viewpoint, the camera starts there under the scene transform, and `0` returns there. When a
`.grv` states a pivot, the camera orbits and frames about that pivot.

## Use the libraries directly (visionOS or custom Metal)

Drive the renderer yourself with `GraciaSDK`, `FrameRing`, and `PlaybackClock`. Configure the
drawable from the pass descriptor because the default color format of `MTKView` is wrong. Set
`camera.reverseZ = pass.usesReverseZ`.

```swift
let context  = try GraciaContext(device: device, commandQueue: queue)
let scene    = try Scene.openGrvFile(context: context, url: url)
let renderer = try SplatsRenderer(context: context)
let pass     = SplatsPassDescriptor.viewer         // metalColorPixelFormat, metalDepthPixelFormat, ...

// Each frame:
scene.setTime(playhead); scene.pump()              // call pump() every frame or nothing decodes
let frame = renderer.render(RenderRequest(
    scenes: [scene], view: camera.renderView(aspect: a, viewHeightPoints: vh),
    targetWidth: w, targetHeight: h, pass: pass, commandBuffer: cb))
let enc = renderer.makeRenderCommandEncoder(cb, descriptor: desc, pass: pass)!  // AFTER render()
frame.color.primary?.execute(into: enc); enc.endEncoding()
```

Three lifetime rules are not enforced by the type system (each violation causes a use-after-free):

- **Call `render(...)` with no encoder open.** Create the render encoder afterward with
  `makeRenderCommandEncoder`.
- **Hold each `Frame` until its command buffer completes**, and keep at most 3 frames in flight
  (`FrameRing` enforces this).
- **Never free a `Scene` or `SplatsRenderer` with a frame in flight.** Use `FrameRing.drain` (or
  drain in-flight frames, call `context.waitUntilIdle()`, release all `Frame` objects, then free).

### Late metadata, viewpoints, and portals

3DGS files load asynchronously, and 4DGS files and streams report `duration == 0` and an empty
`boundingBox` until `pump()` brings metadata in. Drive playback UI from `scene.isDynamic` (or
`group.hasDynamic` on `SceneGroup`), never from `duration > 0`. Pump every scene on each frame;
when `isSettled` flips true, reframe the camera. The renderer sizes its GPU splat capacity
automatically.

- **Viewpoints:** Pass `viewpoint: pose` to any `Scene` initializer to set one local `Pose` for
  both `viewpoints.display` and `viewpoints.vr`. Omit it or pass `nil` to use the file viewpoints
  once metadata arrives. Map a pose under a model matrix with `worldPose(of:model:)`. On a flat
  screen, call `camera.place(eye:orientation:)` at 60 degrees vertical FOV. On a headset, call
  `vrPlacement(viewpoint:head:)` to place the headset eye at `viewpoint.position`, upright, in
  `viewpoint` heading while the headset keeps its pitch and roll tilt.
- **Pivot and portal:** A settled single `.grv` can expose `pivot` (transform with
  `model.transform(point:)` and pass to `camera.frame(bounds:adaptive:pivot:)`) and `portalBBox`
  (frame on it instead of `adaptiveBBox`). On each frame of a portal scene, pass `scene.portalFollow`
  to `camera.follow(_:)`.
- **Status:** When a scene draws nothing and `pump()` returns false, read `scene.status`:
  `.unsupported` needs a newer SDK, and `.failed` is unplayable.
- **Helpers:** `splatsCount` reports the splats of the active frame for 4DGS or total splats for
  3DGS. `SceneGroup` composites multiple scenes as one (`pivot`, `portalBBox`, and `portalFollow`
  apply to single-scene groups). `CameraInput` maps pointer, scroll, magnify, and `CameraKey` input
  (pointer Y is down; call `releaseAllKeys()` on focus loss).

### Sound

The SDK mixes `.grv` sounds directly. `GraciaContext` defaults to `audio: .device` (default
playback device). On iOS and visionOS, configure `AVAudioSession` (for example `.playback`),
because the SDK does not modify your audio session. Each frame:

```swift
scene.setTime(playhead)
scene.setSpeed(moves ? playbackSpeed : 0)                // 0 while paused, held, or scrubbed
context.setListener(cameraToWorld: view.cameraToWorld)   // in a headset, head pose between eyes
```

A scene plays no sound until you set a speed between `0.5` and `2.0`. Emitter sounds spatialize in
scene space under the scene transform; non-emitter sounds play at the listener. `setVolume(_:)`
scales scene gain. To mix into your own audio engine, initialize `GraciaContext` with
`audio: .host(sampleRate:channels:)` and call `readAudio(into:frameCount:)` on your audio thread.
To disable audio decode and fetch, pass `audio: .none`.

See the full sample apps in [`iOS/README.md`](iOS/README.md) (2D viewer and AR),
[`AVP/README.md`](AVP/README.md) (immersive multiview stereo), and
[`RealityKit/README.md`](RealityKit/README.md) (macOS RealityKit depth occlusion).

## Controls (`mac-viewer`)

`drag` orbit or look · `right-drag` / `⌥-drag` / two-finger trackpad scroll pan · wheel /
`⌥-scroll` / pinch zoom · `wasd rf qe` fly (`⇧` sprint; wheel sets speed) · `c` toggle Orbit/Look ·
`space` play/pause · `0` reset view · `m` mix/split · hold `b` split dividers · `⌘O` open files ·
`⌘L` open stream · `⌘K` set scene flag · top-right sliders adjust each scene visibility and HSV
grade · drag-and-drop files. Fly speed scales with scene radius.

## Test

```sh
swift build
swift test
```

## Contribute

Bug fixes, new examples, platform fixes, and documentation changes are welcome.

- **MIT-licensed files (Part B of [LICENSE](LICENSE)):** issues and pull requests are welcome.
- **Prebuilt artifacts (Part A of [LICENSE](LICENSE)):** open issues with reproduction steps.

When you open a pull request, you agree that your contribution uses the MIT License (Part B of
[LICENSE](LICENSE)).
