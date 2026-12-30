//
//  Composites a Gracia scene over the live ARKit camera feed.
//
//  Per frame: draw the camera image (a full-screen quad), then blend the splats on top using
//  ARKit's own camera pose and projection. The scene sits at a world-space anchor the user taps to
//  place, scaled to a comfortable real-world size.
//

import ARKit
import GraciaSDK
import Metal
import QuartzCore
import UIKit
import simd

struct ARStatus {
    var isPlaced: Bool
    var visibleSplats: UInt32
    var hasDynamic: Bool
}

final class ARSplatsRenderer {
    private let pass = SplatsPassDescriptor(
        colorFormat: .rgba8Unorm, depth: .splats(format: .d16Unorm, reverseZ: false))
    private let pixelFormat: MTLPixelFormat = .rgba8Unorm
    private let ring = FrameRing()
    private var clock = PlaybackClock()

    let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let layer: CAMetalLayer
    let context: GraciaContext
    private let renderer: SplatsRenderer
    private let background: CameraBackground
    private let environment: EnvironmentProbe

    private var scene: Scene?
    private var depthTexture: (any MTLTexture)?

    private(set) var environmentLightingEnabled = false
    private var forcedPreset: [Float]?
    private var worldSH: [SIMD3<Float>]?
    private var envApplied = false

    var usingProbe: Bool { environmentLightingEnabled && forcedPreset == nil }

    private var anchor: SIMD3<Float>?
    private var userYaw: Float = 0
    private var userScale: Float = 1
    private let targetRadius: Float = 0.3

    var isPlaying: Bool {
        get { clock.isPlaying }
        set { clock.isPlaying = newValue }
    }
    private var lastTime: CFTimeInterval = 0

    var onStatus: ((ARStatus) -> Void)?
    var hasPlacement: Bool { anchor != nil }
    var scenePosition: SIMD3<Float>? { anchor }

    init(layer: CAMetalLayer) throws {
        guard let device = MTLCreateSystemDefaultDevice(),
            let queue = device.makeCommandQueue()
        else { throw GraciaError.contextCreationFailed }
        self.device = device
        self.queue = queue
        self.layer = layer

        layer.device = device
        layer.pixelFormat = pixelFormat
        layer.framebufferOnly = true

        context = try GraciaContext(device: device, commandQueue: queue)
        renderer = try SplatsRenderer(context: context)
        background = try CameraBackground(device: device, colorPixelFormat: pixelFormat)
        environment = try EnvironmentProbe(device: device, queue: queue)
    }

    func updateEnvironmentProbe(_ cube: any MTLTexture) {
        guard let raw = environment.project(cube) else {
            print("gracia AR: env probe projection failed (type=\(cube.textureType.rawValue))")
            return
        }
        let calibrated = calibrate(raw)
        worldSH = calibrated
        print("gracia AR: env DC=\(calibrated[0]) (raw DC=\(raw[0]))")
    }

    // MARK: - Environment presets

    static let presets: [(name: String, sh: [Float])] = [
        ("Daylight", envSH(3.62, 3.54, 3.37, 0.5, 0.45, 0.4)),
        ("Cloudy", envSH(3.19, 3.26, 3.44, 0.05, 0.05, 0.07)),
        ("Sunset", envSH(4.08, 3.01, 1.95, 0.25, 0.12, 0.02, 0.15, 0.06, 0, -0.3, -0.12, 0)),
        ("Indoor", envSH(3.72, 3.37, 2.84, 0.3, 0.25, 0.15)),
        ("Shade", envSH(3.12, 3.3, 3.72, 0.1, 0.15, 0.3)),
        ("Night", envSH(2.48, 2.66, 3.01, 0.08, 0.1, 0.15)),
    ]

    private static func envSH(_ values: Float...) -> [Float] {
        var c = values
        while c.count < 12 { c.append(0) }
        var out = [Float]()
        for k in 0..<4 {
            out.append(c[k * 3]); out.append(c[k * 3 + 1]); out.append(c[k * 3 + 2])
            out.append(k == 0 ? envScale : 0)
        }
        return out
    }

    func applyPreset(_ sh: [Float]) {
        forcedPreset = sh
        environmentLightingEnabled = true
    }

    func useProbe() {
        forcedPreset = nil
        environmentLightingEnabled = true
    }

    func disableEnvironment() {
        forcedPreset = nil
        environmentLightingEnabled = false
    }

    deinit {
        ring.drain(context: context) { scene = nil }
    }

    // MARK: - Scene

    func load(url: URL) throws {
        let loaded = try Scene(context: context, source: try SceneSource.file(url))
        ring.drain(context: context) { self.scene = loaded }
        clock.reset(for: SceneGroup([loaded]))
    }

    // MARK: - Placement

    func place(at position: SIMD3<Float>) {
        anchor = position
        userYaw = 0
        userScale = 1
    }

    func place(using frame: ARFrame, distance: Float = 1.0) {
        let t = frame.camera.transform
        let eye = SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let forward = -SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z)
        place(at: eye + normalized(forward, fallback: SIMD3(0, 0, -1)) * distance)
    }

    func addYaw(_ radians: Float) { userYaw += radians }
    func multiplyScale(_ factor: Float) { userScale = min(max(userScale * factor, 0.05), 20) }
    func togglePlayback() { isPlaying.toggle() }

    private func modelMatrix(anchor: SIMD3<Float>, scene: Scene) -> simd_float4x4 {
        let bb = scene.boundingBox
        let centre = bb.center
        let radius = max(bb.radius, 1e-4)
        let s = (targetRadius / radius) * userScale

        let rot = simd_float3x3(simd_quatf(angle: userYaw, axis: SIMD3(0, 1, 0)))
        let rs = simd_float3x3(rot.columns.0 * s, rot.columns.1 * s, rot.columns.2 * s)
        let translation = anchor - rs * centre
        return simd_float4x4(
            SIMD4(rs.columns.0, 0),
            SIMD4(rs.columns.1, 0),
            SIMD4(rs.columns.2, 0),
            SIMD4(translation, 1))
    }

    // MARK: - Frame

    func render(frame: ARFrame, orientation: UIInterfaceOrientation, viewportSize: CGSize) {
        let now = CACurrentMediaTime()
        let dt = lastTime == 0 ? 0 : min(now - lastTime, 0.25)
        lastTime = now

        if let scene {
            clock.advance(dt: dt, group: SceneGroup([scene]))
            applyEnvironmentLighting(to: scene)
        }
        background.update(frame: frame, orientation: orientation, viewportSize: viewportSize)

        _ = ring.acquire()
        var committed = false
        defer { if !committed { ring.release() } }

        guard let drawable = layer.nextDrawable(),
            let commandBuffer = queue.makeCommandBuffer()
        else { return }

        let width = drawable.texture.width
        let height = drawable.texture.height
        ensureDepth(width: width, height: height)

        var frames: [Frame] = []
        if clock.hasSettled, let scene, let anchor, scene.isSettled {
            scene.setTransform(modelMatrix(anchor: anchor, scene: scene))
            let view = RenderView(
                projection: frame.camera.projectionMatrix(
                    for: orientation, viewportSize: viewportSize, zNear: 0.05, zFar: 1000),
                cameraToWorld: frame.camera.viewMatrix(for: orientation).inverse)
            context.setListener(cameraToWorld: view.cameraToWorld)
            frames = [
                renderer.render(RenderRequest(
                    scenes: [scene], view: view,
                    targetWidth: UInt32(width), targetHeight: UInt32(height),
                    pass: pass, commandBuffer: commandBuffer))
            ]
        }
        clock.recordBuffering(frames: frames)

        let splatDesc = MTLRenderPassDescriptor()
        splatDesc.colorAttachments[0].texture = drawable.texture
        splatDesc.colorAttachments[0].loadAction = .clear
        splatDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        splatDesc.colorAttachments[0].storeAction = .store
        if let splatFrame = frames.first {
            splatDesc.depthAttachment.texture = depthTexture
            splatDesc.depthAttachment.loadAction = .clear
            splatDesc.depthAttachment.clearDepth = pass.clearDepth
            splatDesc.depthAttachment.storeAction = .dontCare
            if let encoder = renderer.makeRenderCommandEncoder(
                commandBuffer, descriptor: splatDesc, pass: pass)
            {
                splatFrame.color.primary?.execute(into: encoder)
                encoder.endEncoding()
            }
        } else if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: splatDesc) {
            encoder.endEncoding()
        }

        let bgDesc = MTLRenderPassDescriptor()
        bgDesc.colorAttachments[0].texture = drawable.texture
        bgDesc.colorAttachments[0].loadAction = .load
        bgDesc.colorAttachments[0].storeAction = .store
        if let bgEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: bgDesc) {
            background.encode(into: bgEncoder, frame: frame)
            bgEncoder.endEncoding()
        }

        ring.commit(frames, on: commandBuffer)
        committed = true
        commandBuffer.present(drawable)
        commandBuffer.commit()

        publishStatus()
    }

    private let shC0: Float = 0.28209479177387814
    private let environmentContrast: Float = 0.5
    static let envScale: Float = 1.0

    private func applyEnvironmentLighting(to scene: Scene) {
        guard environmentLightingEnabled else {
            if envApplied { scene.setEnvironmentSH(nil); envApplied = false }
            return
        }
        if let forcedPreset {
            scene.setEnvironmentSH(forcedPreset)
            envApplied = true
            return
        }
        guard let worldSH else { return }
        scene.setEnvironmentSH(packSH(worldSH))
        envApplied = true
    }

    private func calibrate(_ sh: [SIMD3<Float>]) -> [SIMD3<Float>] {
        let peak = max(sh[0].x, sh[0].y, sh[0].z, 0.01)
        let s = 1 / (shC0 * peak)
        let d = s * environmentContrast
        return [sh[0] * s, sh[1] * d, sh[2] * d, sh[3] * d]
    }

    private func packSH(_ coeffs: [SIMD3<Float>]) -> [Float] {
        var out = [Float]()
        out.reserveCapacity(16)
        for (k, c) in coeffs.enumerated() {
            out.append(c.x)
            out.append(c.y)
            out.append(c.z)
            out.append(k == 0 ? Self.envScale : 0)
        }
        return out
    }

    private func ensureDepth(width: Int, height: Int) {
        if let d = depthTexture, d.width == width, d.height == height { return }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pass.metalDepthPixelFormat, width: width, height: height, mipmapped: false)
        desc.usage = .renderTarget
        desc.storageMode = .memoryless
        depthTexture = device.makeTexture(descriptor: desc)
    }

    private func publishStatus() {
        onStatus?(
            ARStatus(
                isPlaced: anchor != nil,
                visibleSplats: renderer.visibleSplatsCount,
                hasDynamic: scene?.isDynamic ?? false))
    }
}
