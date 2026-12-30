# Gracia Apple SDK — Migration Guide (`main` to v1)

This guide updates Swift code from `main` to v1 (`GraciaSDK`, `GraciaView`, `GraciaRealityKit`).
No legacy compatibility shims remain.

## 1. Symbol Map

| `main` symbol or call | v1 replacement |
| --- | --- |
| `import GraciaCamera` | `import GraciaSDK` (`GraciaCamera` folds into `GraciaSDK`) |
| `GraciaContext(device:commandQueue:cacheDirectory:)` | `GraciaContext(device:commandQueue:asyncCompile:audio:)` (manages `Caches/Gracia` internally) |
| `SplatsRenderer(context:maxSplatsCount:vr:)` | `SplatsRenderer(context:legacyPipeline:)` (grows capacity and promotes stereo automatically; adds `releaseMemory(commandBuffer:)`) |
| `MotionPassDescriptor`, `renderer.emitMeshDrawCalls(...)` | Removed (pass `mesh: MeshPassDescriptor` inside `RenderRequest`) |
| `renderer.render(scenes:views:...commandBuffer:)` | `renderer.render(RenderRequest(...))` |
| `PassDrawCalls.mono` | `PassDrawCalls.primary` (and `executeMultiview(into:viewport:)` for stereo multiview) |
| `Scene(url:context:)` / `Scene(streamURL:...)` / `Scene(grvURL:...)` / `Scene.Kind` / `Scene.audioData` / `Scene.splatsBudget` | `Scene(context:source:viewpoint:)` (`SceneSource`: `.plyFile`, `.sogFile`, `.gufFile`, `.mintFile`, `.mintStream`, `.mintApi`, `.grvFile`, `.grvStream`) or `Scene.openPlyFile`/`openSogFile`/`openGufFile`/`openMintFile`/`openMintStream`/`openMintApi`/`openGrvFile`/`openGrvStream`; `scene.splatsCount` |
| `VideoStatus` (`.ok`, `.failed`, `.unsupported`, `.headHash`) | `SceneStatus` (`.ok`, `.failed`, `.unsupported`) |
| `MeshPassDescriptor.colorFormat: ColorFormat` | `MeshPassDescriptor.colorFormat: ColorFormat?` (`nil` for depth-only) |
| `scene.isVideo` / `group.hasVideo` | `scene.isDynamic` / `group.hasDynamic` |
| `Scene.frameSplatsCount` / `SceneGroup.frameSplatsCount` | `Scene.splatsCount` / `SceneGroup.splatsCount` |
| `camera.setBBox(_:adaptive:pivot:reposition:)` | `camera.frame(bounds:adaptive:pivot:reposition:)` |
| `camera.eyePosition` / `camera.orientation` | `camera.pose.position` / `camera.pose.rotation` (or one `camera.view()` snapshot) |
| `GraciaCamera.KeyCode` / `CameraInput.keyDown(keyCode:)` | `CameraKey` option set (`input.keyDown(.w)`); macOS `KeyCode` moves to `GraciaView` |
| `SceneTransform` / `view.setSceneTransform(SceneTransform?)` | `simd_float4x4(translation:rotation:scale:)` / `view.setSceneTransform(_ matrix: simd_float4x4)` |
| `GraciaMetalView` / iOS `SplatsMetalView` | `GraciaView.SplatsSceneView` (cross-platform macOS and iOS) |
| `GraciaView.SceneStatus` (`hasVideo`, `frameSplatsCount`) | `GraciaView.PlayerStatus` (`hasDynamic`, `splatsCount`) |
| `GraciaPostProcessEffect`, `GraciaRealityHybrid`, `GraciaTextureHost` | Removed (use `GraciaRealityBridge` or `GraciaARViewPostProcess`) |
| `mac-viewer --grv <url> --head <file>` | `mac-viewer --stream <url>` (`--head` removed from CLI) |

## 2. Structural and Behavior Rules

1. **Three library products:** Remove `GraciaCamera` from `Package.swift` and XcodeGen specs.
   Depend on `GraciaView` (macOS or iOS), `GraciaRealityKit`, or `GraciaSDK`.
2. **Asynchronous 3DGS load:** 3DGS scenes (`.ply`, `.sog`, `.guf`) now load on a worker thread.
   Call `scene.pump()` (or `PlaybackClock.advance`) on every frame for both 3DGS and 4DGS until
   `isSettled` flips true, then frame the camera.
3. **No renderer rebuild on settle:** `SplatsRenderer` grows GPU capacity and promotes mono to
   stereo automatically. Create one renderer for each viewport and keep it across reloads and
   settle. Call `renderer.releaseMemory(commandBuffer:)` to free GPU buffers between scenes.
4. **Shared `FrameRing` and `PlaybackClock`:** `GraciaSDK` provides `FrameRing` (3-frame GPU ring
   budget plus `drain(context:_:)`) and `PlaybackClock` (4DGS clock, buffering stall, audio speed,
   and 3DGS/4DGS settle detection).
5. **Strong context ownership and always-on splat readback:** `Scene` retains `GraciaContext`.
   Visible splat count always reads back without `setFlag("splats_count_readback", true)`.
6. **Cross-platform `GraciaView`:** `SplatsSceneView` runs on both macOS and iOS. Remove custom
   iOS `MTKView` subclasses and depend on `GraciaView`.

## 3. Before and After

```swift
// main
import GraciaSDK
import GraciaCamera

let ctx = try GraciaContext(device: device, commandQueue: queue, cacheDirectory: cache)
let scene = try Scene(url: url, context: ctx)
let renderer = try SplatsRenderer(context: ctx, maxSplatsCount: max(scene.splatsBudget, 1))
renderer.setFlag("splats_count_readback", true)
let frame = renderer.render(
    scenes: [scene], view: view, targetWidth: w, targetHeight: h, pass: .viewer, commandBuffer: cb)
frame.color.mono?.execute(into: encoder)

// v1
import GraciaSDK

let ctx = try GraciaContext(device: device, commandQueue: queue)
let scene = try Scene.openGrvFile(context: ctx, url: url)
let renderer = try SplatsRenderer(context: ctx)
let frame = renderer.render(RenderRequest(
    scenes: [scene], view: view, targetWidth: w, targetHeight: h, pass: .viewer, commandBuffer: cb))
frame.color.primary?.execute(into: encoder)
```

## 4. Verification Checklist

1. Remove `GraciaCamera` from `Package.swift` and XcodeGen project files.
2. Confirm zero legacy symbols remain:
   `rg "GraciaCamera|VideoStatus|\\.headHash|maxSplatsCount|splatsBudget|cacheDirectory|SceneTransform|GraciaMetalView|SplatsMetalView|MotionPassDescriptor|emitMeshDrawCalls|frameSplatsCount|isVideo|hasVideo|\\.mono\\b|setBBox\\(" Sources/`
3. Build and test on macOS (`swift test`) and device slices (`xcodebuild -destination 'generic/platform=iOS'` and `'generic/platform=visionOS'`).
