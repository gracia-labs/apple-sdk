//
//  RealityKit <-> GraciaSDK bridge and ARView post-process adapter.
//
//  Defaults to .rgba8Unorm (4 B/px) + .d16Unorm (2 B/px) direct tile depth composited against
//  RealityKit in one half4 compute dispatch. Auto-resizes and auto-promotes mono to stereo.
//

import Foundation
import GraciaSDK
import Metal
import QuartzCore
import RealityKit
import simd

#if !os(visionOS)
import Combine
#endif

/// Thread-safe bridge owning a `GraciaContext`, auto-resizing `SplatsRenderer`, `Scene`, and 3-frame ring.
public final class GraciaRealityBridge: @unchecked Sendable {
    public let colorFormat: ColorFormat
    public let depthFormat: DepthFormat
    public let audio: AudioOutput

    private struct State {
        var source: SceneSource?
        var generation = 0
        var model = matrix_identity_float4x4
        var cameraToWorld = matrix_identity_float4x4
        var hasCamera = false
        var isPlaying = true
        var playbackSpeed: Double = 1
        var seek: Double?
        var bounds: GraciaSDK.BoundingBox = .empty
    }

    private let lock = NSLock()
    private let renderLock = NSLock()
    private let ring = FrameRing()
    private var state = State()
    private var clock = PlaybackClock()

    private var device: (any MTLDevice)?
    private var context: GraciaContext?
    private var renderer: SplatsRenderer?
    private var compositor: Compositor?
    private var scene: GraciaSDK.Scene?
    private var loadedGeneration = -1
    private var lastTime: CFTimeInterval = 0
    private var offscreenColor: (any MTLTexture)?
    private var offscreenDepth: (any MTLTexture)?

    public init(
        colorFormat: ColorFormat = .rgba8Unorm,
        depthFormat: DepthFormat = .d16Unorm,
        audio: AudioOutput = .device
    ) {
        self.colorFormat = colorFormat
        self.depthFormat = depthFormat
        self.audio = audio
    }

    deinit { invalidate() }

    // MARK: - Controls (thread-safe)

    public func load(_ source: SceneSource) {
        lock.withLock { state.source = source; state.generation &+= 1 }
    }

    public func load(url: URL, head: Data? = nil) {
        if let source = try? SceneSource.file(url, head: head) { load(source) } else { unload() }
    }

    public func load(streamURL: String, head: Data? = nil, token: String? = nil) {
        load(.stream(streamURL, head: head, token: token))
    }

    public func unload() {
        lock.withLock { state.source = nil; state.generation &+= 1 }
    }

    public func setModelMatrix(_ m: simd_float4x4) { lock.withLock { state.model = m } }

    public func setCameraToWorld(_ m: simd_float4x4) {
        lock.withLock { state.cameraToWorld = m; state.hasCamera = true }
    }

    public var isPlaying: Bool {
        get { lock.withLock { state.isPlaying } }
        set { lock.withLock { state.isPlaying = newValue } }
    }

    public var playbackSpeed: Double {
        get { lock.withLock { state.playbackSpeed } }
        set { lock.withLock { state.playbackSpeed = min(max(newValue, 0), 8) } }
    }

    public func seek(to time: Double) { lock.withLock { state.seek = max(0, time) } }

    public var boundingBox: GraciaSDK.BoundingBox { lock.withLock { state.bounds } }

    @MainActor
    public func sync(entity: Entity, camera: Entity? = nil) {
        setModelMatrix(entity.transformMatrix(relativeTo: nil))
        if let camera { setCameraToWorld(camera.transformMatrix(relativeTo: nil)) }
    }

    // MARK: - Lifecycle

    public func prepare(device: any MTLDevice, commandQueue: (any MTLCommandQueue)? = nil) {
        renderLock.withLock { prepareLocked(device: device, commandQueue: commandQueue) }
    }

    public func invalidate() {
        renderLock.withLock { invalidateLocked() }
    }

    private func prepareLocked(device: any MTLDevice, commandQueue: (any MTLCommandQueue)? = nil) {
        if self.device === device, context != nil, renderer != nil, compositor != nil { return }
        invalidateLocked()
        guard let queue = commandQueue ?? device.makeCommandQueue(),
            let ctx = try? GraciaContext(device: device, commandQueue: queue, audio: audio),
            let ren = try? SplatsRenderer(context: ctx),
            let comp = try? Compositor(device: device)
        else { return }
        self.device = device
        self.context = ctx
        self.renderer = ren
        self.compositor = comp
    }

    private func invalidateLocked() {
        ring.drain(context: context) {
            scene = nil; renderer = nil
            offscreenColor = nil; offscreenDepth = nil
            compositor = nil; context = nil; device = nil
            loadedGeneration = -1
            clock = PlaybackClock()
            lastTime = 0
        }
    }

    // MARK: - Render (render thread)

    /// Renders splats offscreen and depth-composites against RealityKit color/depth into `targetColor`.
    public func encodeComposite(
        sourceColor: any MTLTexture,
        sourceDepth: (any MTLTexture)?,
        targetColor: any MTLTexture,
        projection: simd_float4x4,
        cameraToWorld: simd_float4x4? = nil,
        commandBuffer: any MTLCommandBuffer
    ) {
        renderLock.withLock {
            if context == nil { prepareLocked(device: commandBuffer.device) }
            guard let compositor else { return }

            let s = takeState()
            stepLifecycle(s)

            let cam = cameraToWorld ?? s.cameraToWorld
            let w = targetColor.width, h = targetColor.height
            guard (cameraToWorld != nil || s.hasCamera), w > 0, h > 0,
                ensureOffscreen(width: w, height: h),
                let spColor = offscreenColor, let spDepth = offscreenDepth
            else {
                compositor.copy(from: sourceColor, to: targetColor, commandBuffer: commandBuffer)
                return
            }

            let drew = encodeSplats(
                state: s, colorTexture: spColor, depthTexture: spDepth,
                views: [RenderView(projection: projection, cameraToWorld: cam)],
                clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0),
                rasterizationRateMap: nil, clearOnSkip: false, commandBuffer: commandBuffer)

            if drew {
                compositor.composite(
                    realityColor: sourceColor, realityDepth: sourceDepth,
                    splatColor: spColor, splatDepth: spDepth, targetColor: targetColor,
                    reverseZ: GraciaMatrix.isReverseZ(projection), commandBuffer: commandBuffer)
            } else {
                compositor.copy(from: sourceColor, to: targetColor, commandBuffer: commandBuffer)
            }
        }
    }

    /// Renders splats directly into a caller-owned RGBA color + depth target (mono or stereo multiview).
    @discardableResult
    public func encodeDirect(
        colorTexture: any MTLTexture,
        depthTexture: any MTLTexture,
        views: [RenderView],
        clearColor: MTLClearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0),
        rasterizationRateMap: (any MTLRasterizationRateMap)? = nil,
        commandBuffer: any MTLCommandBuffer
    ) -> Bool {
        renderLock.withLock {
            if context == nil { prepareLocked(device: commandBuffer.device) }
            let s = takeState()
            stepLifecycle(s)
            return encodeSplats(
                state: s, colorTexture: colorTexture, depthTexture: depthTexture, views: views,
                clearColor: clearColor, rasterizationRateMap: rasterizationRateMap,
                clearOnSkip: true, commandBuffer: commandBuffer)
        }
    }

    // MARK: - Internals

    private func encodeSplats(
        state s: State,
        colorTexture: any MTLTexture,
        depthTexture: any MTLTexture,
        views: [RenderView],
        clearColor: MTLClearColor,
        rasterizationRateMap: (any MTLRasterizationRateMap)?,
        clearOnSkip: Bool,
        commandBuffer: any MTLCommandBuffer
    ) -> Bool {
        guard let first = views.first else { return false }
        let reverseZ = GraciaMatrix.isReverseZ(first.projection)
        let stereo: StereoMode = views.count > 1 ? .multiview : .multipass
        let pass = SplatsPassDescriptor(
            colorFormat: colorFormat,
            depth: .splats(format: depthFormat, reverseZ: reverseZ),
            stereo: stereo, depthStereo: stereo)

        let desc = MTLRenderPassDescriptor()
        desc.colorAttachments[0].texture = colorTexture
        desc.colorAttachments[0].loadAction = .clear
        desc.colorAttachments[0].storeAction = .store
        desc.colorAttachments[0].clearColor = clearColor
        desc.depthAttachment.texture = depthTexture
        desc.depthAttachment.loadAction = .clear
        desc.depthAttachment.storeAction = depthTexture.storageMode == .memoryless ? .dontCare : .store
        desc.depthAttachment.clearDepth = pass.clearDepth
        if views.count > 1, colorTexture.textureType == .type2DArray {
            desc.renderTargetArrayLength = views.count
        }
        if let rasterizationRateMap { desc.rasterizationRateMap = rasterizationRateMap }

        guard clock.hasSettled, let scene, let renderer,
            ring.acquire(timeout: .now() + .milliseconds(100))
        else {
            if clearOnSkip { commandBuffer.makeRenderCommandEncoder(descriptor: desc)?.endEncoding() }
            return false
        }

        scene.setTransform(s.model)
        context?.setListener(cameraToWorld: first.cameraToWorld)

        let frame = renderer.render(RenderRequest(
            scenes: [scene], views: views,
            targetWidth: UInt32(max(colorTexture.width, 1)),
            targetHeight: UInt32(max(colorTexture.height, 1)),
            pass: pass, commandBuffer: commandBuffer))
        clock.recordBuffering(frames: [frame])

        if let enc = renderer.makeRenderCommandEncoder(commandBuffer, descriptor: desc, pass: pass) {
            if views.count > 1 {
                let vp = MTLViewport(
                    originX: 0, originY: 0,
                    width: Double(colorTexture.width), height: Double(colorTexture.height),
                    znear: 0, zfar: 1)
                frame.color.executeMultiview(into: enc, viewport: vp)
            } else {
                frame.color.primary?.execute(into: enc)
            }
            enc.endEncoding()
        }

        ring.commit([frame], on: commandBuffer)
        return true
    }

    private func takeState() -> State {
        lock.withLock { let copy = state; state.seek = nil; return copy }
    }

    private func stepLifecycle(_ s: State) {
        if s.generation != loadedGeneration { reload(s.source, generation: s.generation) }

        let now = CACurrentMediaTime()
        let dt = lastTime == 0 ? 0 : min(now - lastTime, 0.25)
        lastTime = now

        guard let scene else { return }
        let group = SceneGroup([scene])
        clock.isPlaying = s.isPlaying
        clock.speed = s.playbackSpeed
        if let seek = s.seek { clock.seek(to: seek, duration: scene.duration) }
        if clock.advance(dt: dt, group: group) { publishBounds() }
    }

    private func reload(_ source: SceneSource?, generation: Int) {
        loadedGeneration = generation
        ring.drain(context: context) {
            scene = source.flatMap { src in context.flatMap { try? GraciaSDK.Scene(context: $0, source: src) } }
            clock.reset(for: scene.map { SceneGroup([$0]) })
            publishBounds()
        }
    }

    private func publishBounds() {
        let box = scene.map { $0.adaptiveBBox.isValid ? $0.adaptiveBBox : $0.boundingBox } ?? .empty
        lock.withLock { state.bounds = box }
    }

    private func ensureOffscreen(width: Int, height: Int) -> Bool {
        guard let device else { return false }
        let cf = colorFormat.metalPixelFormat, df = depthFormat.metalPixelFormat
        if let c = offscreenColor, let d = offscreenDepth,
            c.width == width, c.height == height, c.pixelFormat == cf, d.pixelFormat == df
        { return true }
        let make = { (fmt: MTLPixelFormat) -> (any MTLTexture)? in
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: fmt, width: width, height: height, mipmapped: false)
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .private
            return device.makeTexture(descriptor: desc)
        }
        guard let c = make(cf), let d = make(df) else { return false }
        offscreenColor = c; offscreenDepth = d
        return true
    }
}

#if !os(visionOS)
/// `ARView` post-process adapter wiring `GraciaRealityBridge` to `arView.renderCallbacks.postProcess`.
public final class GraciaARViewPostProcess: @unchecked Sendable {
    public let bridge: GraciaRealityBridge
    private var subscription: (any Cancellable)?

    public init(bridge: GraciaRealityBridge = GraciaRealityBridge()) { self.bridge = bridge }

    @MainActor
    public func attach(to arView: ARView, entity: Entity) {
        arView.renderCallbacks.prepareWithDevice = { [weak self] in self?.bridge.prepare(device: $0) }
        arView.renderCallbacks.postProcess = { [weak self] ctx in
            self?.bridge.encodeComposite(
                sourceColor: ctx.sourceColorTexture,
                sourceDepth: ctx.sourceDepthTexture,
                targetColor: ctx.targetColorTexture,
                projection: ctx.projection,
                commandBuffer: ctx.commandBuffer)
        }
        subscription = arView.scene.subscribe(to: SceneEvents.Update.self) {
            [weak self, weak arView, weak entity] _ in
            MainActor.assumeIsolated {
                guard let self, let arView, let entity else { return }
                self.bridge.sync(entity: entity)
                self.bridge.setCameraToWorld(arView.cameraTransform.matrix)
            }
        }
    }

    @MainActor
    public func detach(from arView: ARView) {
        subscription?.cancel()
        subscription = nil
        arView.renderCallbacks.postProcess = nil
        arView.renderCallbacks.prepareWithDevice = nil
        bridge.invalidate()
    }
}
#endif

// MARK: - Embedded half4 Metal compute compositor

extension GraciaRealityBridge {
    final class Compositor {
        let device: any MTLDevice
        private let depthPSO: any MTLComputePipelineState
        private let colorPSO: any MTLComputePipelineState
        private let copyPSO: any MTLComputePipelineState

        init(device: any MTLDevice) throws {
            self.device = device
            let lib = try device.makeLibrary(source: Self.msl, options: nil)
            depthPSO = try device.makeComputePipelineState(function: lib.makeFunction(name: "compositeDepth")!)
            colorPSO = try device.makeComputePipelineState(function: lib.makeFunction(name: "compositeColor")!)
            copyPSO = try device.makeComputePipelineState(function: lib.makeFunction(name: "copyColor")!)
        }

        func copy(from src: any MTLTexture, to dst: any MTLTexture, commandBuffer: any MTLCommandBuffer) {
            if src.pixelFormat == dst.pixelFormat, src.width == dst.width, src.height == dst.height,
                let blit = commandBuffer.makeBlitCommandEncoder()
            {
                blit.copy(from: src, to: dst); blit.endEncoding(); return
            }
            guard dst.usage.contains(.shaderWrite), let enc = commandBuffer.makeComputeCommandEncoder() else { return }
            enc.setComputePipelineState(copyPSO)
            enc.setTexture(src, index: 0); enc.setTexture(dst, index: 1)
            dispatch(enc, copyPSO, dst.width, dst.height); enc.endEncoding()
        }

        func composite(
            realityColor: any MTLTexture, realityDepth: (any MTLTexture)?,
            splatColor: any MTLTexture, splatDepth: any MTLTexture,
            targetColor: any MTLTexture, reverseZ: Bool, commandBuffer: any MTLCommandBuffer
        ) {
            guard targetColor.usage.contains(.shaderWrite),
                let enc = commandBuffer.makeComputeCommandEncoder()
            else { return }
            var rev: UInt32 = reverseZ ? 1 : 0
            if let realityDepth {
                enc.setComputePipelineState(depthPSO)
                enc.setTexture(realityColor, index: 0); enc.setTexture(realityDepth, index: 1)
                enc.setTexture(splatColor, index: 2); enc.setTexture(splatDepth, index: 3)
                enc.setTexture(targetColor, index: 4)
                enc.setBytes(&rev, length: MemoryLayout<UInt32>.size, index: 0)
                dispatch(enc, depthPSO, targetColor.width, targetColor.height)
            } else {
                enc.setComputePipelineState(colorPSO)
                enc.setTexture(realityColor, index: 0); enc.setTexture(splatColor, index: 1)
                enc.setTexture(targetColor, index: 2)
                dispatch(enc, colorPSO, targetColor.width, targetColor.height)
            }
            enc.endEncoding()
        }

        private func dispatch(
            _ enc: any MTLComputeCommandEncoder, _ pso: any MTLComputePipelineState, _ w: Int, _ h: Int
        ) {
            let tw = pso.threadExecutionWidth
            let th = max(1, pso.maxTotalThreadsPerThreadgroup / tw)
            enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        }

        private static let msl = """
        #include <metal_stdlib>
        using namespace metal;

        inline half4 linearizeSplatColor(half4 splat) {
            // Remove premultiplication before the sRGB conversion, then restore it.
            half3 srgb = saturate(splat.rgb / splat.a);
            half3 linear = select(srgb / 12.92h,
                                  powr((srgb + 0.055h) / 1.055h, half3(2.4h)),
                                  srgb > 0.04045h);
            return half4(linear * splat.a, splat.a);
        }

        kernel void copyColor(
            texture2d<half, access::read> src [[texture(0)]],
            texture2d<half, access::write> dst [[texture(1)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
            dst.write(src.read(gid), gid);
        }

        kernel void compositeDepth(
            texture2d<half, access::read> rkColor [[texture(0)]],
            depth2d<float, access::read> rkDepth [[texture(1)]],
            texture2d<half, access::read> spColor [[texture(2)]],
            depth2d<float, access::read> spDepth [[texture(3)]],
            texture2d<half, access::write> dst [[texture(4)]],
            constant uint &reverseZ [[buffer(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
            half4 sp = spColor.read(gid);
            half4 rk = rkColor.read(gid);
            if (sp.a < 1e-3h) { dst.write(rk, gid); return; }
            sp = linearizeSplatColor(sp);
            float rkD = rkDepth.read(gid);
            float spD = spDepth.read(gid);
            bool inFront = reverseZ ? (spD >= rkD) : (spD <= rkD);
            half4 out = inFront
                ? half4(sp.rgb + rk.rgb * (1.0h - sp.a), sp.a + rk.a * (1.0h - sp.a))
                : half4(rk.rgb + sp.rgb * (1.0h - rk.a), rk.a + sp.a * (1.0h - rk.a));
            dst.write(out, gid);
        }

        kernel void compositeColor(
            texture2d<half, access::read> rkColor [[texture(0)]],
            texture2d<half, access::read> spColor [[texture(1)]],
            texture2d<half, access::write> dst [[texture(2)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
            half4 sp = spColor.read(gid);
            half4 rk = rkColor.read(gid);
            if (sp.a < 1e-3h) { dst.write(rk, gid); return; }
            sp = linearizeSplatColor(sp);
            dst.write(half4(sp.rgb + rk.rgb * (1.0h - sp.a), sp.a + rk.a * (1.0h - sp.a)), gid);
        }
        """
    }
}
