//
//  The immersive stereo player: a Compositor Services render loop that draws a Gracia scene into the
//  Vision Pro display, one eye per texture-array slice, driven by the head pose from ARKit.
//
//  Threading: Compositor Services calls the `CompositorLayer` render closure on the main actor, so
//  `start()` immediately hands off to a dedicated thread. Everything below runs there; it talks to
//  the UI only through the lock-guarded ``RenderLink``.
//

import ARKit
import CompositorServices
import GraciaSDK
import Metal
import QuartzCore
import simd

final class ImmersiveRenderer {
    private let layerRenderer: LayerRenderer
    private let link: RenderLink

    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let context: GraciaContext?
    private let renderer: SplatsRenderer?
    private let pass: SplatsPassDescriptor
    private let ring = FrameRing()
    private var clock = PlaybackClock()
    private let onExit: (@Sendable () -> Void)?

    private var group: SceneGroup?
    private var loadedGeneration = -1
    private var statusError: String?

    let gestureController = SpatialGestureController()
    private var needsPlacement = false

    private var lastTime: CFTimeInterval = 0
    private var smoothedDt: CFTimeInterval = 1.0 / 90
    private var smoothedFPS: Double = 0

    private let arSession = ARKitSession()
    private let worldTracking = WorldTrackingProvider()

    init(layerRenderer: LayerRenderer, link: RenderLink, onExit: (@Sendable () -> Void)? = nil) {
        self.layerRenderer = layerRenderer
        self.link = link
        self.onExit = onExit

        let device = layerRenderer.device
        self.device = device
        self.queue = device.makeCommandQueue()!
        let ctx = try? GraciaContext(device: device, commandQueue: queue)
        self.context = ctx
        self.renderer = ctx.flatMap { try? SplatsRenderer(context: $0) }
        self.pass = ImmersiveRenderer.makePass(for: layerRenderer)
    }

    private static func makePass(for layerRenderer: LayerRenderer) -> SplatsPassDescriptor {
        let cfg = layerRenderer.configuration
        let color: ColorFormat = {
            switch cfg.colorFormat {
            case .rgba16Float: .rgba16Float
            case .rgba8Unorm: .rgba8Unorm
            // Not `.rgba8Srgb`: the SDK's colors are already sRGB, and Metal would encode them again.
            case .rgba8Unorm_srgb: .rgba8Unorm
            case .rgba32Float: .rgba32Float
            default: .rgba16Float
            }
        }()
        let depth: DepthFormat = {
            switch cfg.depthFormat {
            case .depth32Float: .d32Float
            case .depth16Unorm: .d16Unorm
            case .depth32Float_stencil8: .d32FloatS8Uint
            default: .d32Float
            }
        }()
        return SplatsPassDescriptor(
            colorFormat: color,
            depth: .splats(format: depth, reverseZ: true),
            sampleCount: 1,
            stereo: .multiview,
            depthStereo: .multiview)
    }

    // MARK: - Thread

    func start() {
        let thread = Thread { [self] in self.run() }
        thread.name = "com.gracia.immersive-render"
        thread.stackSize = 4 << 20
        thread.start()
    }

    private func run() {
        startTracking()
        loop: while true {
            switch layerRenderer.state {
            case .paused:
                layerRenderer.waitUntilRunning()
            case .running:
                autoreleasepool { renderFrame() }
            case .invalidated:
                break loop
            @unknown default:
                break loop
            }
        }
        teardown()
        onExit?()
    }

    private func startTracking() {
        guard WorldTrackingProvider.isSupported else { return }
        let session = arSession
        let provider = worldTracking
        Task { try? await session.run([provider]) }
    }

    private func teardown() {
        ring.drain(context: context) { group = nil }
        let session = arSession
        Task { session.stop() }
    }

    // MARK: - Frame

    private func renderFrame() {
        guard let frame = layerRenderer.queryNextFrame() else { return }

        frame.startUpdate()
        let inputs = link.takeInputs()
        loadSceneIfNeeded(inputs)
        let dt = tickClock()
        advancePlayback(inputs: inputs, dt: dt)
        frame.endUpdate()

        guard let timing = frame.predictTiming() else { return }
        LayerRenderer.Clock().wait(until: timing.optimalInputTime)

        frame.startSubmission()

        let drawables = frame.queryDrawables()
        guard !drawables.isEmpty else { return }
        defer { frame.endSubmission() }

        let deviceAnchor = worldTracking.queryDeviceAnchor(
            atTimestamp: drawables[0].frameTiming.presentationTime.timeInterval)
        placeScene(inputs: inputs, anchor: deviceAnchor)

        let canRender = ring.acquire(timeout: .now() + .milliseconds(200))

        guard let commandBuffer = queue.makeCommandBuffer() else {
            if canRender { ring.release() }
            return
        }

        if canRender {
            var heldFrames: [GraciaSDK.Frame] = []
            for drawable in drawables {
                if let held = encode(
                    drawable, inputs: inputs, anchor: deviceAnchor, commandBuffer: commandBuffer)
                {
                    heldFrames.append(held)
                }
            }
            clock.recordBuffering(frames: heldFrames)
            for drawable in drawables { drawable.encodePresent(commandBuffer: commandBuffer) }
            ring.commit(heldFrames, on: commandBuffer)
        } else {
            for drawable in drawables { drawable.encodePresent(commandBuffer: commandBuffer) }
        }
        commandBuffer.commit()

        publishStatus()
    }

    private func placeScene(inputs: RenderLink.Inputs, anchor deviceAnchor: DeviceAnchor?) {
        if inputs.recenter { needsPlacement = true; link.consumeRecenter() }

        if needsPlacement, let scene = group?.scenes.first {
            let head = deviceAnchor?.isTracked == true ? deviceAnchor?.originFromAnchorTransform : nil
            if let viewpoint = scene.viewpoints.vr {
                gestureController.resetToMatrix(GesturePlacement.atViewpoint(viewpoint, head: head))
                needsPlacement = false
            } else {
                let box = scene.adaptiveBBox.isValid ? scene.adaptiveBBox : scene.boundingBox
                if box.isValid {
                    gestureController.resetToMatrix(GesturePlacement.initial(box: box, head: head))
                    needsPlacement = false
                }
            }
        }

        gestureController.update()
        group?.setTransform(gestureController.modelMatrix)
    }

    private func encode(
        _ drawable: LayerRenderer.Drawable, inputs: RenderLink.Inputs,
        anchor: DeviceAnchor?, commandBuffer: any MTLCommandBuffer
    ) -> GraciaSDK.Frame? {
        drawable.deviceAnchor = anchor
        let worldFromDevice = anchor?.originFromAnchorTransform ?? matrix_identity_float4x4
        context?.setListener(cameraToWorld: worldFromDevice)

        let views: [RenderView] = drawable.views.indices.map { i in
            let projection = drawable.computeProjection(convention: .rightUpBack, viewIndex: i)
            let cameraToWorld = worldFromDevice * drawable.views[i].transform
            return RenderView(projection: projection, cameraToWorld: cameraToWorld)
        }

        let viewport = drawable.views[0].textureMap.viewport
        let width = UInt32(max(viewport.width, 1))
        let height = UInt32(max(viewport.height, 1))

        var held: GraciaSDK.Frame?
        if clock.hasSettled, let renderer, let scenes = group?.scenes, !scenes.isEmpty {
            held = renderer.render(RenderRequest(
                scenes: scenes, views: views, targetWidth: width, targetHeight: height,
                pass: pass, commandBuffer: commandBuffer))
        }

        let clearAlpha = inputs.immersion.isPassthrough ? 0.0 : 1.0
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture =
            drawable.colorTextures[0].makeTextureView(pixelFormat: pass.metalColorPixelFormat)
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].storeAction = .store
        descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: clearAlpha)
        descriptor.depthAttachment.texture = drawable.depthTextures[0]
        descriptor.depthAttachment.loadAction = .clear
        descriptor.depthAttachment.storeAction = .store
        descriptor.depthAttachment.clearDepth = pass.clearDepth
        descriptor.renderTargetArrayLength = drawable.views.count
        if let rateMap = drawable.rasterizationRateMaps.first {
            descriptor.rasterizationRateMap = rateMap
        }

        let encoder: (any MTLRenderCommandEncoder)?
        if let renderer {
            encoder = renderer.makeRenderCommandEncoder(commandBuffer, descriptor: descriptor, pass: pass)
        } else {
            encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
        }
        guard let encoder else { return held }

        held?.color.executeMultiview(into: encoder, viewport: viewport)
        encoder.endEncoding()
        return held
    }

    // MARK: - Scene lifecycle

    private func loadSceneIfNeeded(_ inputs: RenderLink.Inputs) {
        guard inputs.sceneGeneration != loadedGeneration else { return }
        loadedGeneration = inputs.sceneGeneration

        ring.drain(context: context) { group = nil }
        clock.reset(for: nil)
        statusError = nil

        guard let context, let url = inputs.sceneURL else { return }
        do {
            let scene = try Scene(context: context, source: try SceneSource.file(url))
            let nextGroup = SceneGroup([scene])
            group = nextGroup
            clock.reset(for: nextGroup)
            needsPlacement = true
        } catch {
            group = nil
            statusError = "\(error)"
        }
    }

    private func advancePlayback(inputs: RenderLink.Inputs, dt: Double) {
        guard let group else { return }
        clock.isPlaying = inputs.isPlaying
        clock.speed = inputs.playbackSpeed
        if let seek = inputs.seek { clock.seek(to: seek, duration: group.duration) }
        if clock.advance(dt: dt, group: group) { needsPlacement = true }
    }

    // MARK: - Clock / status

    private func tickClock() -> Double {
        let now = CACurrentMediaTime()
        if lastTime == 0 {
            smoothedDt = 1.0 / 90
        } else {
            let raw = min(now - lastTime, 0.25)
            smoothedDt += (raw - smoothedDt) * 0.2
        }
        lastTime = now
        if smoothedDt > 0 { smoothedFPS += (1 / smoothedDt - smoothedFPS) * 0.1 }
        return smoothedDt
    }

    private func publishStatus() {
        var status = ImmersiveStatus()
        if let scene = group?.scenes.first {
            status.sceneName = scene.name
            status.loaded = true
            status.isDynamic = scene.isDynamic
            status.splatsCount = scene.splatsCount
            status.visibleSplats = renderer?.visibleSplatsCount ?? 0
            status.duration = scene.duration
            status.playhead = clock.playhead
            status.buffering = clock.isBuffering
        }
        status.fps = smoothedFPS
        status.gpuBytes = context?.gpuAllocatedBytes ?? 0
        status.errorMessage = statusError
        link.publish(status)
    }
}

extension LayerRenderer.Clock.Instant {
    var timeInterval: TimeInterval {
        let c = LayerRenderer.Clock.Instant.epoch.duration(to: self).components
        return TimeInterval(c.seconds) + TimeInterval(c.attoseconds) / 1e18
    }
}
