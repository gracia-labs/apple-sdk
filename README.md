# Gracia SDK for Apple platforms

Render Gaussian-splat scenes (static 3DGS captures and 4DGS volumetric video) in Swift with Metal.

For coding agents that set up this SDK in an application, start with [`AGENTS.md`](AGENTS.md).

```swift
let view = try SplatsSceneView(device: device)   // macOS: full viewer
try view.load(urls: [sceneURL])
window.contentView = view
```

Orbit, pan, fly, zoom, video playback, audio, and drag-and-drop are built into `SplatsSceneView`.

## Products

| Product | Platforms | Role |
| --- | --- | --- |
| `GraciaSDK` | macOS · iOS · visionOS | Scene loader, Metal renderer, audio mixer, and depth resolver (`Foundation`, `Metal`, `simd`) |
| `GraciaCamera` | macOS · iOS · visionOS | Camera and input (`orbit`, `look`, `fly`, `zoom`; depends on `GraciaSDK`, no UI framework) |
| `GraciaRealityKit` | macOS · iOS · visionOS | RealityKit bridge with direct splat-pass depth and compute composite; see [`RealityKit/README.md`](RealityKit/README.md) |
| `GraciaView` | macOS | Drop-in `MTKView` (`SplatsSceneView`, `GraciaMetalView`; AppKit + MetalKit) |
| `mac-viewer` | macOS | Demo executable: `swift run mac-viewer scene.mint` |

`GraciaSDK` and `GraciaCamera` use no UI framework. On iOS and visionOS, attach your own view or
use `GraciaRealityKit`.

**Formats:** `.ply`, `.guf`, `.sog` (static), `.mint`, `.grv` (video).
**Requires:** macOS 14 · iOS 16.4 · visionOS 26, Swift 6, Apple silicon or physical iOS / Vision Pro
device.

## Install

Add the package to `Package.swift` and depend on `GraciaView` (macOS), `GraciaRealityKit`
(RealityKit), or `GraciaSDK` and `GraciaCamera` (iOS, visionOS, or custom Metal loop):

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
swift run mac-viewer --grv https://.../scene.grv --head scene.grv.head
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
| **`.grv` stream** | Stream a `.grv` from any HTTP(S) range host (pass `head:` if head-hashed) | `view.load(grvURL: urlString, head: data)` |

`streamURL` and `grvURL` take `String` values. A `.grv` with a head hash opens only with its head:
local `.grv` files read `<file>.head` beside them automatically, and `head:` supplies detached head
bytes for streams or custom paths. In `mac-viewer`, pass positional paths, `--stream <url>`,
`--stream <url> --token <t>`, or `--grv <url> --head <file>`.

Demo 4DGS files are for demonstration and evaluation only, not redistribution or publication. See
[CONTENT-LICENSE](CONTENT-LICENSE). For custom 4DGS content, write to support@gracia.ai.

## Use the view (macOS)

`SplatsSceneView` (an `MTKView` subclass) owns the renderer, camera, playback, input, audio, and
frame pace. Do not add a draw loop. A static scene renders on demand. A video or stream renders
continuously and pauses while the window is not key.

```swift
try view.load(urls: urls, layout: .split)      // or load(streamURL:token:) / load(grvURL:head:)
try view.toggleLayout()                        // .mix <-> .split
view.isPlaying = true; view.playbackSpeed = 1.5
view.seek(to: 2.5)                             // works while paused
view.onStatus = { s in hud.stringValue = "\(Int(s.fps)) fps · \(s.visibleSplats) splats" }
view.snapshot(to: pngURL, afterFrames: 20) { _ in }
```

The camera frames the scene box (or `portalBBox` on a single portal `.grv`). When a `.grv` states a
display viewpoint, the camera starts there under the scene transform, and `0` returns there. When a
`.grv` states a pivot, the camera orbits and frames about that pivot.

## Use the libraries directly (iOS / visionOS)

Drive the renderer yourself. Configure the drawable from the pass descriptor because the default
color format of `MTKView` is wrong. Set `camera.reverseZ = pass.usesReverseZ`.

```swift
let context  = try GraciaContext(device: device, commandQueue: queue)
let scene    = try Scene(url: url, context: context)
let renderer = try SplatsRenderer(context: context, maxSplatsCount: scene.splatsBudget)
let pass     = SplatsPassDescriptor.viewer         // metalColorPixelFormat, metalDepthPixelFormat, ...

// Each frame:
scene.setTime(playhead); scene.pump()              // call pump() every frame or nothing decodes
let frame = renderer.render(scenes: [scene], view: camera.renderView(aspect: a, viewHeightPoints: vh),
                            targetWidth: w, targetHeight: h, pass: pass, commandBuffer: cb)
let enc = renderer.makeRenderCommandEncoder(cb, descriptor: desc, pass: pass)!  // AFTER render()
frame.color.mono?.execute(into: enc); enc.endEncoding()
```

Three lifetime rules are not enforced by the type system (each violation causes a use-after-free):

- **Call `render(...)` with no encoder open.** Create the render encoder afterward with
  `makeRenderCommandEncoder`.
- **Hold each `Frame` until its command buffer completes**, and keep at most 3 frames in flight.
- **Never free a `Scene` or `SplatsRenderer` with a frame in flight.** Drain in-flight frames, call
  `context.waitUntilIdle()`, release all `Frame` objects, then free.

### Late metadata, viewpoints, and portals

Streams and `.grv` files report `duration == 0`, empty `boundingBox`, and a placeholder
`splatsBudget` until `pump()` brings metadata in. Drive the render loop from `scene.isVideo` (or
`group.hasVideo` on `SceneGroup`), never from `duration > 0`. When `isSettled` flips true, rebuild
the renderer on `splatsBudget` and reframe the camera.

- **Viewpoints:** Pass `viewpoint: pose` to any `Scene` initializer to set one local `Pose` for
  both `viewpoints.display` and `viewpoints.vr`. Omit it or pass `nil` to use the file viewpoints
  once the metadata arrives. Map a pose under a model matrix with `worldPose(of:model:)`. On a flat
  screen, call `camera.place(eye:orientation:)` at 60 degrees vertical FOV. On a headset, call
  `vrPlacement(viewpoint:head:)` to place the headset eye at `viewpoint.position`, upright, in
  `viewpoint` heading while the headset keeps its pitch and roll tilt.
- **Pivot and portal:** A settled single `.grv` can expose `pivot` (transform with
  `model.transform(point:)` and pass to `camera.setBBox(_:adaptive:pivot:)`) and `portalBBox`
  (frame on it instead of `adaptiveBBox`). On each frame of a portal scene, pass `scene.portalFollow`
  to `camera.follow(_:)`.
- **Status:** When a `.grv` plays nothing and `pump()` returns false, read `scene.status`:
  `.headHash` needs `head:`, `.unsupported` needs a newer SDK, and `.failed` is unplayable.
- **Helpers:** `frameSplatsCount` reports the splat count of the last rendered frame. `SceneGroup`
  composites multiple scenes as one (`pivot`, `portalBBox`, and `portalFollow` apply to single-scene
  groups). `CameraInput` maps pointer, scroll, magnify, and key input (pointer Y is down; call
  `releaseAllKeys()` on focus loss).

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
To disable audio decode and fetch, pass `audio: .none`. `.mint` MP3 bytes are exposed in
`scene.audioData`.

See the full sample apps in [`iOS/README.md`](iOS/README.md) (2D viewer and AR),
[`AVP/README.md`](AVP/README.md) (immersive multiview stereo), and
[`RealityKit/README.md`](RealityKit/README.md) (macOS RealityKit depth occlusion).

## Controls (`mac-viewer`)

`drag` orbit or look · `right-drag` / `⌥-drag` / two-finger trackpad scroll pan · wheel /
`⌥-scroll` / pinch zoom · `wasd rf qe` fly (`⇧` sprint; wheel sets speed) · `c` toggle Orbit/Look ·
`space` play/pause · `0` reset view · `m` mix/split · hold `b` split dividers · `⌘O` open files ·
`⌘L` open MINT stream · `⌘K` set scene flag · top-right sliders adjust each scene's visibility and HSV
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
